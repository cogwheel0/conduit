import 'dart:async' show unawaited;
import 'dart:convert';
import 'dart:collection';
import 'dart:io' show Platform;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/features/native_screens/native_screen_choice.dart'
    show kNativeScreensBuilt, nativeScreensOfferedProvider;
import 'package:conduit_core/models/account_metadata.dart';

import '../../settings/settings_opener.dart';
import '../../../core/network/image_header_utils.dart';

import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryUserProvider;

import 'package:conduit_core/services/api_service.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/services/native_sheet_hydration_service.dart';

import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directConnectionProfilesProvider;

import '../../../shared/services/navigation_service.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../core/utils/native_sheet_utils.dart';
import '../../../core/utils/account_display.dart' show AccountCardKind;

import 'package:conduit_core/utils/profile_avatar.dart'
    show extractAvatarInitials, isDefaultProfileImageUrl;
import 'package:conduit_core/utils/user_avatar_utils.dart';

import 'package:conduit_core/utils/user_display_name.dart';

import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';

import '../../hermes/widgets/hermes_connection_switcher.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/user_avatar.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart'
    show SidebarSearchFocusScope;

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import '../../workspace/providers/workspace_capabilities_provider.dart';
import '../../settings/settings_root.dart';
import '../providers/sidebar_providers.dart';
import 'drawer_shell_page.dart' show restFocusInAppShortcuts;
import 'sidebar_monogram_avatar.dart';

part 'sidebar_user_pill.g.dart';

typedef SidebarNativeProfilePresenter = Future<bool> Function(
  NativeProfileSheetConfig config,
);

const double _sidebarProfileAvatarSize = 36;

/// The native profile button's photo or monogram, inside its 44 pt glass
/// button with a thin rim of glass around it: it reads as one of the bar's
/// glass buttons rather than as a heavier disc beside them.
const double _sidebarNativeProfileAvatarSize = _sidebarProfileAvatarSize;
const int _sidebarAvatarMaximumSourceDimension = 8192;
const int _sidebarAvatarMaximumSourcePixels = 32 * 1024 * 1024;
const double _sidebarAvatarMaximumAspectRatio = 64;
const int _sidebarAvatarMaximumDecodeDimension = 512;
const int _sidebarAvatarMaximumEncodedBytes = 2 * 1024 * 1024;

@visibleForTesting
Future<Uint8List?> rasterizeSidebarNativeAvatar(
  Uint8List bytes, {
  required double devicePixelRatio,
}) async {
  if (bytes.isEmpty) return null;
  final scale = devicePixelRatio.isFinite
      ? devicePixelRatio.clamp(1.0, 4.0)
      : 1.0;
  final canvasPixels = (TouchTarget.minimum * scale).round();
  final avatarPixels = (_sidebarNativeProfileAvatarSize * scale).round();
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  ui.Image? source;
  ui.Image? output;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final sourceWidth = descriptor.width;
    final sourceHeight = descriptor.height;
    final shortestSide = sourceWidth < sourceHeight
        ? sourceWidth
        : sourceHeight;
    final longestSide = sourceWidth > sourceHeight ? sourceWidth : sourceHeight;
    final sourcePixels = sourceWidth * sourceHeight;
    if (shortestSide <= 0 ||
        longestSide > _sidebarAvatarMaximumSourceDimension ||
        sourcePixels > _sidebarAvatarMaximumSourcePixels ||
        longestSide / shortestSide > _sidebarAvatarMaximumAspectRatio) {
      return null;
    }

    final decodeScale = longestSide > _sidebarAvatarMaximumDecodeDimension
        ? _sidebarAvatarMaximumDecodeDimension / longestSide
        : 1.0;
    final targetWidth = (sourceWidth * decodeScale).round().clamp(
      1,
      sourceWidth,
    );
    final targetHeight = (sourceHeight * decodeScale).round().clamp(
      1,
      sourceHeight,
    );
    codec = await descriptor.instantiateCodec(
      targetWidth: targetWidth,
      targetHeight: targetHeight,
    );
    source = (await codec.getNextFrame()).image;

    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final sourceSide = source.width < source.height
        ? source.width.toDouble()
        : source.height.toDouble();
    final sourceRect = ui.Rect.fromLTWH(
      (source.width - sourceSide) / 2,
      (source.height - sourceSide) / 2,
      sourceSide,
      sourceSide,
    );
    final inset = (canvasPixels - avatarPixels) / 2;
    final destinationRect = ui.Rect.fromLTWH(
      inset,
      inset,
      avatarPixels.toDouble(),
      avatarPixels.toDouble(),
    );
    canvas.save();
    canvas.clipPath(ui.Path()..addOval(destinationRect));
    canvas.drawImageRect(
      source,
      sourceRect,
      destinationRect,
      ui.Paint()..filterQuality = ui.FilterQuality.high,
    );
    canvas.restore();
    final picture = recorder.endRecording();
    try {
      output = await picture.toImage(canvasPixels, canvasPixels);
    } finally {
      picture.dispose();
    }
    final data = await output.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) return null;
    return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'Failed to rasterize native sidebar avatar',
      error: error,
      stackTrace: stackTrace,
      scope: 'navigation/sidebar/native-avatar',
    );
    return null;
  } finally {
    output?.dispose();
    source?.dispose();
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}

/// Nullable platform seam so the iOS native-sheet failure fallback is
/// deterministic in widget tests.
final sidebarNativeProfilePresenterProvider =
    Provider<SidebarNativeProfilePresenter?>((ref) {
      if (!Platform.isIOS) return null;
      return NativeSheetBridge.instance.presentProfileMenu;
    });

/// Counts native Settings sheet openings, so a profile refresh started for
/// one opening never reaches the next.
int _nativeProfileSheetGeneration = 0;

typedef SidebarNativeAvatarRequest = ({ApiService api, String avatarUrl});

@immutable
class SidebarNativeAvatarRasterRequest {
  const SidebarNativeAvatarRasterRequest({
    required this.cacheKey,
    required this.bytes,
    required this.devicePixelRatio,
  });

  final String cacheKey;
  final Uint8List bytes;
  final double devicePixelRatio;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is SidebarNativeAvatarRasterRequest &&
          cacheKey == other.cacheKey &&
          devicePixelRatio == other.devicePixelRatio;

  @override
  int get hashCode => Object.hash(cacheKey, devicePixelRatio);
}

@riverpod
Future<Uint8List?> sidebarNativeAvatarBytes(
  Ref ref,
  SidebarNativeAvatarRequest request,
) => ref
    .watch(nativeSheetAvatarBytesHydratorProvider)
    .loadAvatarBytes(api: request.api, avatarUrl: request.avatarUrl);

@riverpod
Future<Uint8List?> sidebarNativeAvatarRaster(
  Ref ref,
  SidebarNativeAvatarRasterRequest request,
) => rasterizeSidebarNativeAvatar(
  request.bytes,
  devicePixelRatio: request.devicePixelRatio,
);

final _sidebarHermesAvatarBytesProvider = FutureProvider<Uint8List?>((ref) {
  return _loadHermesAvatarBytes();
});

/// Cached bytes of the Hermes agent icon, used as the native profile-sheet
/// avatar in Hermes-only mode (loaded once, then reused).
Uint8List? _hermesAvatarBytesCache;
Future<Uint8List?> _loadHermesAvatarBytes() async {
  if (_hermesAvatarBytesCache != null) return _hermesAvatarBytesCache;
  try {
    final data = await rootBundle.load('assets/icons/hermes_agent.png');
    return _hermesAvatarBytesCache = data.buffer.asUint8List();
  } catch (error, stackTrace) {
    DebugLogger.error(
      'Failed to load Hermes profile avatar asset',
      error: error,
      stackTrace: stackTrace,
      scope: 'navigation/sidebar/hermes-avatar',
    );
    return null;
  }
}

/// Resolves the best available current user for sidebar UI.
dynamic resolveSidebarUser(WidgetRef ref) {
  final authUser = ref.watch(currentUserProvider2);
  final asyncUser = ref.watch(currentUserProvider);
  return asyncUser.maybeWhen(
    data: (value) => value ?? authUser,
    orElse: () => authUser,
  );
}

/// Route used when the native profile sheet is unavailable or not presented.
/// Accountless direct-primary installs have no Open WebUI profile surface.
String sidebarProfileFallbackRouteName({
  required bool directPrimary,
  required bool hasOpenWebUiUser,
}) => RouteNames.profile;

/// Builds one stable native glass avatar button on iOS 26 and Flutter
/// platform-family fallbacks everywhere else.
@visibleForTesting
Widget buildSidebarProfileButton({
  required bool supportsNativeGlass,
  required VoidCallback onPressed,
  required AdaptiveButtonStyle fallbackStyle,
  Color? fallbackColor,
  Color? nativeSymbolColor,
  Uint8List? nativeAvatarBytes,
  required Widget child,
}) {
  const buttonKey = ValueKey<String>('sidebar-profile-button');

  if (supportsNativeGlass) {
    final avatarBytes = nativeAvatarBytes;
    final nativeButton = CNButton.icon(
      key: avatarBytes == null
          ? const ValueKey<String>('sidebar-profile-native-placeholder')
          : ObjectKey(avatarBytes),
      icon: avatarBytes == null
          ? CNSymbol(
              'person.crop.circle.fill',
              size: IconSize.large,
              color: nativeSymbolColor ?? fallbackColor,
            )
          : null,
      imageAsset: avatarBytes == null
          ? null
          // The image is the whole button's canvas, the photo or monogram
          // centred in it at its own diameter.
          : CNImageAsset('', imageData: avatarBytes, size: TouchTarget.minimum),
      onPressed: onPressed,
      config: const CNButtonConfig(
        padding: EdgeInsets.zero,
        minHeight: TouchTarget.minimum,
        width: TouchTarget.minimum,
        style: CNButtonStyle.glass,
      ),
    );
    return SizedBox.square(
      key: buttonKey,
      dimension: TouchTarget.minimum,
      child: nativeButton,
    );
  }

  return AdaptiveButton.child(
    key: buttonKey,
    onPressed: onPressed,
    style: fallbackStyle,
    color: fallbackColor,
    size: AdaptiveButtonSize.large,
    padding: EdgeInsets.zero,
    minSize: const Size(TouchTarget.minimum, TouchTarget.minimum),
    useSmoothRectangleBorder: false,
    child: child,
  );
}

/// Profile button used as the sidebar adaptive app bar leading widget.
class SidebarProfileAppBarLeading extends ConsumerStatefulWidget {
  const SidebarProfileAppBarLeading({super.key});

  @override
  ConsumerState<SidebarProfileAppBarLeading> createState() =>
      _SidebarProfileAppBarLeadingState();
}

/// What the sidebar's profile button shows for the account in charge: its
/// photo or initials and, when [raster], the image its native glass button
/// draws (a [TouchTarget.minimum] canvas with the photo or initials centred
/// on it), which the native chat list draws too. Null when there is no
/// account to show.
SidebarProfileImage? watchSidebarProfileImage(
  BuildContext context,
  WidgetRef ref, {
  required bool raster,
}) {
  // Nobody's, also beside an account that was there before it.
  final demo = ref.watch(reviewerModeProvider);
  final user = demo ? null : resolveSidebarUser(ref);
  final hermesOnly = !demo && ref.watch(hermesOnlyModeProvider);
  final directPrimary =
      !demo && ref.watch(preferredBackendProvider) == PreferredBackend.direct;
  // With LibreChat in charge there is no Open WebUI user: the button
  // stands for the LibreChat account.
  final libreChatUser =
      !demo &&
          ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
      ? ref.watch(primaryUserProvider)
      : null;
  if (user == null &&
      !demo &&
      !hermesOnly &&
      !directPrimary &&
      libreChatUser == null) {
    return null;
  }

  final api = ref.watch(apiServiceProvider);
  final l10n = AppLocalizations.of(context)!;
  final directTitle = l10n.directConnectionsTitle;
  final hermesName = ref.watch(hermesMarkedConnectionNameProvider);
  final displayName = demo
      ? l10n.demoBadge
      : libreChatUser != null
      ? (libreChatUser.displayName.isEmpty
            ? l10n.libreChatTitle
            : libreChatUser.displayName)
      : hermesOnly
      ? hermesName ?? kHermesDefaultConnectionName
      : directPrimary && user == null
      ? directTitle
      : deriveUserDisplayName(user, fallback: l10n.userFallbackName);
  // The button's initials and avatar stand for the same account as its
  // name: LibreChat's, when it is in charge, over a Hermes connection.
  final hermesShown = hermesOnly && libreChatUser == null;
  final initial = hermesShown
      ? hermesConnectionInitials(hermesName)
      : directPrimary && user == null
      ? directTitle.characters.first.toUpperCase()
      : displayName.isEmpty
      ? 'U'
      : displayName.characters.first.toUpperCase();
  // Open WebUI gives a user without a photo a grey silhouette; show their
  // initials on a neutral disc instead, as iOS does for a contact. A
  // LibreChat account in charge has no photo here, so it is drawn the same
  // way, never with the parked Open WebUI user's photo.
  final showsMonogram =
      demo ||
      libreChatUser != null ||
      (!hermesOnly &&
          user != null &&
          isDefaultProfileImageUrl(deriveUserProfileImage(user)));
  final monogram = extractAvatarInitials(displayName);
  final avatarUrl = hermesOnly || user == null || showsMonogram
      ? null
      : resolveUserAvatarUrlForUser(api, user);
  final inlineAvatarBytes = _decodeDataImage(avatarUrl);
  final rawNativeAvatarBytes = !raster
      ? null
      : hermesShown
      ? ref.watch(_sidebarHermesAvatarBytesProvider).asData?.value
      : inlineAvatarBytes ??
            (api == null || avatarUrl == null || avatarUrl.isEmpty
                ? null
                : ref
                      .watch(
                        sidebarNativeAvatarBytesProvider((
                          api: api,
                          avatarUrl: avatarUrl,
                        )),
                      )
                      .asData
                      ?.value);
  final nativeAvatarBytes = raster && showsMonogram
      ? ref
            .watch(
              sidebarMonogramRasterProvider((
                initials: monogram,
                canvasExtent: TouchTarget.minimum,
                diameter: _sidebarNativeProfileAvatarSize,
                devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                brightness: context.conduitTheme.isDark
                    ? Brightness.dark
                    : Brightness.light,
              )),
            )
            .asData
            ?.value
      : rawNativeAvatarBytes == null
      ? null
      : ref
            .watch(
              sidebarNativeAvatarRasterProvider(
                SidebarNativeAvatarRasterRequest(
                  cacheKey:
                      '${avatarUrl ?? 'hermes'}:'
                      '${rawNativeAvatarBytes.length}:'
                      '${identityHashCode(rawNativeAvatarBytes)}',
                  bytes: rawNativeAvatarBytes,
                  devicePixelRatio: MediaQuery.devicePixelRatioOf(context),
                ),
              ),
            )
            .asData
            ?.value;

  return (
    showsMonogram: showsMonogram,
    monogram: monogram,
    avatarUrl: avatarUrl,
    initial: initial,
    nativeAvatarBytes: nativeAvatarBytes,
  );
}

/// See [watchSidebarProfileImage].
typedef SidebarProfileImage = ({
  bool showsMonogram,
  String monogram,
  String? avatarUrl,
  String initial,
  Uint8List? nativeAvatarBytes,
});

class _SidebarProfileAppBarLeadingState
    extends ConsumerState<SidebarProfileAppBarLeading> {
  bool _openingProfile = false;

  Future<void> _openProfile(Future<void> Function() present) async {
    // Claim the opening before navigation or account loading can yield.
    if (_openingProfile) return;
    _openingProfile = true;
    try {
      await present();
    } finally {
      _openingProfile = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final supportsNativeGlass = conduitSupportsNativeGlass();
    final profile = watchSidebarProfileImage(
      context,
      ref,
      raster: supportsNativeGlass,
    );
    if (profile == null) return const SizedBox.shrink();
    final (
      :showsMonogram,
      :monogram,
      :avatarUrl,
      :initial,
      :nativeAvatarBytes,
    ) = profile;
    final l10n = AppLocalizations.of(context)!;
    final iconColor = context.conduitTheme.textPrimary;
    final useOpaqueFallback = conduitUsesOpaqueGlassFallback();
    final style = useOpaqueFallback
        ? AdaptiveButtonStyle.plain
        : AdaptiveButtonStyle.glass;

    Future<void> presentProfile() async {
      await Navigator.of(context).maybePop();
      if (!context.mounted) return;
      // The app opens Settings, as Command-comma does: the native sheet on
      // iOS, whatever is on screen, else the Flutter pages.
      final open = ref.read(settingsOpenerProvider).open;
      if (open != null) {
        await open();
        return;
      }
      await NativeSettingsSheet(ref).open(context);
    }

    // Exclude the native glass button's own node so VoiceOver announces one
    // labelled control instead of an unlabelled avatar image.
    return Semantics(
      label: l10n.account,
      button: true,
      excludeSemantics: true,
      onTap: () => _openProfile(presentProfile),
      child: buildSidebarProfileButton(
        supportsNativeGlass: supportsNativeGlass,
        onPressed: () => _openProfile(presentProfile),
        fallbackStyle: style,
        fallbackColor: useOpaqueFallback ? iconColor : null,
        nativeSymbolColor: iconColor,
        nativeAvatarBytes: nativeAvatarBytes,
        child: showsMonogram
            ? SidebarMonogramAvatar(
                key: const ValueKey<String>('sidebar-profile-monogram'),
                initials: monogram,
                size: _sidebarProfileAvatarSize,
              )
            : ClipRRect(
                borderRadius: BorderRadius.circular(AppBorderRadius.avatar),
                child: UserAvatar(
                  size: _sidebarProfileAvatarSize,
                  imageUrl: avatarUrl,
                  initials: initial,
                ),
              ),
      ),
    );
  }
}

/// Registers the app's way of opening Settings for as long as [ref]'s widget
/// lives, and returns how to take it back. Called from the app's root, so the
/// account button, Command-comma and any other entry present the same sheet
/// whatever is on screen: the native one on iOS and iPadOS, else the Flutter
/// pages.
VoidCallback registerAppSettingsOpener(WidgetRef ref) {
  // Claimed while the sheet is built and presented, so a second tap or key
  // press that lands while the accounts load does not present it twice.
  var opening = false;
  Future<void> open() async {
    final context = NavigationService.context;
    if (opening || context == null || !context.mounted) return;
    opening = true;
    final String? fallback;
    try {
      fallback = await NativeSettingsSheet(ref).present(context);
    } finally {
      opening = false;
    }
    // The Flutter pages, once: a second request finds them showing. Not
    // awaited, as in [NativeSettingsSheet.open].
    if (fallback == null || !context.mounted || flutterSettingsShowing()) {
      return;
    }
    unawaited(context.pushNamed(fallback));
  }

  final opener = ref.read(settingsOpenerProvider)..register(open);
  return () => opener.unregister(open);
}

/// Whether the Flutter Settings pages are on screen.
bool flutterSettingsShowing() {
  final path = NavigationService.topMatchedLocation;
  return path == Routes.profile ||
      path?.startsWith('${Routes.profile}/') == true;
}

/// The account a Settings sheet was being built for is no longer the one in
/// use.
final class _OwnerChanged implements Exception {
  const _OwnerChanged();
}

/// Opens Settings from anywhere in the app: the native sheet where iOS can
/// present it, built for the account in use, else the Flutter pages. The
/// account button, Command-comma and any other entry open it the same way.
final class NativeSettingsSheet {
  NativeSettingsSheet(this.ref);

  /// A ref that outlives the sheet: the app root's.
  final WidgetRef ref;

  /// Opens Settings from [context], a context under the app's navigator, and
  /// completes once it is presented or the Flutter pages are pushed.
  ///
  /// The push is not awaited: go_router completes it only when its page is
  /// popped, never when a redirect, a `go` or a refresh drops or rebuilds the
  /// page, so a wait for it could outlast Settings.
  Future<void> open(BuildContext context) async {
    final fallback = await present(context);
    if (fallback == null || !context.mounted || flutterSettingsShowing()) {
      return;
    }
    unawaited(context.pushNamed(fallback));
  }

  /// Presents the native sheet, built for the account in use. Returns the
  /// Flutter Settings route to open instead when it cannot be presented, or
  /// null once it was, or when [context] is gone.
  ///
  /// Another account can take over while the sheet's account is read; the
  /// sheet is then built again for that one, never from both.
  Future<String?> present(BuildContext context) async {
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await _present(context, _owner());
      } on _OwnerChanged {
        if (!context.mounted) return null;
      }
    }
    return null;
  }

  /// Whom the sheet is for: the account, its server session and the backend
  /// in charge.
  Object _owner() => (
    ref.read(reviewerModeProvider),
    ref.read(currentUserProvider2)?.id,
    ref.read(apiServiceProvider),
    ref.read(preferredBackendProvider),
    ref.read(hermesOnlyModeProvider),
    ref.read(hermesMarkedConnectionNameProvider),
  );

  /// Throws [_OwnerChanged] once the sheet is for someone other than [owner].
  void _stillFor(Object owner) {
    if (_owner() != owner) throw const _OwnerChanged();
  }

  Future<String?> _present(BuildContext context, Object owner) async {
    final nativeProfilePresenter = ref.read(
      sidebarNativeProfilePresenterProvider,
    );
    final demo = ref.read(reviewerModeProvider);
    final authUser = ref.read(currentUserProvider2);
    final dynamic user = demo
        ? null
        : ref
              .read(currentUserProvider)
              .maybeWhen(
                data: (value) => value ?? authUser,
                orElse: () => authUser,
              );
    final hermesOnly = !demo && ref.read(hermesOnlyModeProvider);
    final directPrimary =
        !demo && ref.read(preferredBackendProvider) == PreferredBackend.direct;
    final libreChatUser =
        !demo &&
            ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? ref.read(primaryUserProvider)
        : null;
    final api = ref.read(apiServiceProvider);
    final l10n = AppLocalizations.of(context)!;
    final hermesName = ref.read(hermesMarkedConnectionNameProvider);
    final displayName = demo
        ? l10n.demoBadge
        : libreChatUser != null
        ? (libreChatUser.displayName.isEmpty
              ? l10n.libreChatTitle
              : libreChatUser.displayName)
        : hermesOnly
        ? hermesName ?? kHermesDefaultConnectionName
        : directPrimary && user == null
        ? l10n.directConnectionsTitle
        : deriveUserDisplayName(user, fallback: l10n.userFallbackName);
    final hermesShown = hermesOnly && libreChatUser == null;
    final initial = hermesShown
        ? hermesConnectionInitials(hermesName)
        : directPrimary && user == null
        ? l10n.directConnectionsTitle.characters.first.toUpperCase()
        : displayName.isEmpty
        ? 'U'
        : displayName.characters.first.toUpperCase();

    // Native sheets do not participate in Flutter's focus traversal.
    // Let the chat input release its keyboard before presenting Settings,
    // its focus kept where the app's keyboard shortcuts still hear keys.
    restFocusInAppShortcuts();
    await WidgetsBinding.instance.endOfFrame;
    if (!context.mounted) return null;
    _stillFor(owner);

    if (nativeProfilePresenter != null) {
      // Pre-load the Hermes avatar bytes (the config builder is sync, and
      // avatarBytes must be supplied up front): without an Open WebUI
      // user, the account card may name a Hermes connection.
      final hermesAvatarBytes = hermesOnly || user == null
          ? await _loadHermesAvatarBytes()
          : null;
      if (!context.mounted) return null;
      _stillFor(owner);
      // The sheet lists the other saved accounts as they are when it opens,
      // so the first open after launch must not beat their load, nor the
      // answers on whether it offers Workspace and Labs.
      await Future.wait([
        _loadSavedAccounts(ref),
        _loadWorkspaceCapabilities(ref),
        // What its Sign Out says that it deletes.
        ref.read(keptOnlyHereProvider.notifier).read(),
        if (kNativeScreensBuilt) ref.read(nativeScreensOfferedProvider.future),
      ]);
      if (!context.mounted) return null;
      _stillFor(owner);
      final hasAccountProfile = !hermesOnly && user != null;
      // The profile editors start from what is stored, so none may open on a
      // profile that was never loaded. The sheet opens at once, with or without
      // a cached one; it is refreshed behind the sheet, which then takes the
      // newer copy, and its Profile page editors wait for that refresh.
      final accountProfile = hasAccountProfile
          ? ref.read(accountProfileProvider).asData?.value
          : null;
      final rootAccount = user == null
          ? null
          : NativeProfileRootAccount(
              displayName: displayName,
              email: settingsUserEmail(user) ?? l10n.noEmailLabel,
            );
      final generation = ++_nativeProfileSheetGeneration;
      // On a cached copy the Profile page waits for the refresh: an
      // editor starts from the text it is given, and an edit of an older one
      // would replace the newer. They are never there before the sheet has a
      // profile.
      var profileState = hasAccountProfile
          ? NativeProfilePageState.loading
          : NativeProfilePageState.unavailable;
      final config = _buildNativeProfileSheetConfig(
        context: context,
        ref: ref,
        accountProfile: accountProfile,
        user: user,
        api: api,
        displayName: displayName,
        initials: initial,
        rootAccount: rootAccount,
        profileState: profileState,
        // Read when the sheet opens, so a toggle made while it was closed
        // is already reflected; the action re-checks on delivery, and an
        // Advanced change made inside the sheet rebuilds these rows.
        visibility: readNativeProfileRootVisibility(ref.read),
        hermesAvatarBytes: hermesAvatarBytes,
      );
      Future<void> refreshProfile({bool read = true}) =>
          _refreshPresentedProfile(
            ref,
            generation: generation,
            read: read,
            shown: accountProfile,
            displayName: displayName,
            initials: initial,
            user: user,
            api: api,
            openedIn: l10n,
            onState: (state) => profileState = state,
          );
      Future<void> showProfile({bool read = true, bool quiet = false}) async {
        if (!read || quiet) return refreshProfile(read: read);
        profileState = NativeProfilePageState.loading;
        await NativeSheetBridge.instance.applyDetailPatch(
          detailId: NativeSheetRoutes.profile,
          items: [
            buildNativeLoadingItem(
              _wordsNow(l10n),
              id: '${NativeSheetRoutes.profile}-loading',
            ),
          ],
        );
        await refreshProfile();
      }

      // Outlives the sidebar this was opened from.
      final container = ProviderScope.containerOf(context, listen: false);
      final hydration = ref.read(nativeSheetHydrationServiceProvider);
      hydration.rememberProfileRoot(
        rootAccount,
        showProfile: hasAccountProfile ? showProfile : null,
        pages: (l10n) {
          final latest = container.read(accountProfileProvider).value;
          final held = latest?.id == (accountProfile?.id ?? authUser?.id)
              ? latest ?? accountProfile
              : accountProfile;
          final profile = held == null
              ? null
              : container.read(accountProfileProvider.notifier).withEdits(held);
          final name = profile?.name.trim() ?? '';
          // The sheet's editors start from the profile it holds, so it takes
          // the one its page shows, and has no editors without.
          final handed =
              profile == null ||
                  profileState != NativeProfilePageState.shown ||
                  !ref.context.mounted
              ? null
              : _nativeAccountProfileUser(
                  ref,
                  l10n: l10n,
                  user: user,
                  api: api,
                  displayName: name.isEmpty ? displayName : name,
                  initials: initial,
                  accountProfile: profile,
                );
          return (
            profile: handed,
            details: buildSettingsRootDetails(
              l10n,
              container.read,
              hasOpenWebUiUser: user != null,
              displayName: name.isEmpty ? displayName : name,
              accountProfile: profile,
              profileState:
                  handed == null && profileState == NativeProfilePageState.shown
                  ? NativeProfilePageState.unavailable
                  : profileState,
            ),
            editors: _profileEditors(l10n),
          );
        },
      );
      final presented = await nativeProfilePresenter(config);
      if (presented) {
        if (hasAccountProfile) unawaited(refreshProfile());
        return null;
      }
      hydration.forgetProfileRoot();
    }

    return sidebarProfileFallbackRouteName(
      directPrimary: directPrimary,
      hasOpenWebUiUser: user != null,
    );
  }

  /// Waits briefly for the saved Open WebUI accounts. The sheet still opens
  /// without them if they fail or take too long; it then lists only this one.
  Future<void> _loadSavedAccounts(WidgetRef ref) async {
    try {
      await Future.wait([
        ref.read(openWebUiAccountsProvider.future),
        // The Accounts page lists them too.
        ref.read(directConnectionProfilesProvider.future),
      ]).timeout(const Duration(seconds: 2));
    } catch (error) {
      DebugLogger.warning(
        'saved-accounts-load-failed',
        scope: 'navigation/profile',
        data: {'error': error.toString()},
      );
    }
  }

  /// Waits briefly for whether the account may manage any Workspace section,
  /// which decides the root's Workspace row. Nothing on screen need have
  /// asked yet when Settings opens from a shortcut; without an answer in time
  /// the row stays hidden, as it does while the answer loads.
  Future<void> _loadWorkspaceCapabilities(WidgetRef ref) async {
    // Listened to meanwhile: a provider only read is not rebuilt when the
    // account it reads for changes, and its answer would never come.
    final listening = ref.listenManual(
      workspaceCapabilitiesProvider,
      (_, _) {},
    );
    try {
      await ref
          .read(workspaceCapabilitiesProvider.future)
          .timeout(const Duration(seconds: 2));
    } catch (error) {
      DebugLogger.warning(
        'workspace-capabilities-load-failed',
        scope: 'navigation/profile',
        data: {'error': error.toString()},
      );
    } finally {
      listening.close();
    }
  }

  /// Refreshes the account profile after the Settings sheet opened on the
  /// cached [shown] copy, hands the sheet the newer one, and then fills in its
  /// Profile page, which waited on a loading row.
  ///
  /// The page's editors start from the profile the sheet holds, so they only
  /// become reachable once that is the copy the server has now: an edit of an
  /// older bio would replace the newer one. When
  /// the refresh fails the copy held is all there is, and the page shows it;
  /// with none the page says so, and Retry on it comes back here.
  ///
  /// Without [read] the profile held is shown as it is. Either way it has the
  /// edits on their way in it, and is looked up last: one may have been saved
  /// while this waited.
  ///
  /// Nothing reaches the sheet once it was closed and opened again, or once
  /// another account signed in: the sheet belongs to the account it was
  /// opened for.
  Future<void> _refreshPresentedProfile(
    WidgetRef ref, {
    required int generation,
    required bool read,
    required AccountMetadata? shown,
    required String displayName,
    required String initials,
    required dynamic user,
    required dynamic api,
    required AppLocalizations openedIn,
    required ValueSetter<NativeProfilePageState> onState,
  }) async {
    if (!ref.context.mounted) return;
    final userId = ref.read(currentUserProvider2)?.id;
    var refreshed = true;
    try {
      if (read) {
        await ref
            .read(accountProfileProvider.notifier)
            .refresh()
            .timeout(const Duration(seconds: 5));
      }
    } catch (error) {
      refreshed = false;
      DebugLogger.warning(
        'account-profile-refresh-failed',
        scope: 'navigation/profile',
        data: {'error': error.toString()},
      );
    }
    if (!ref.context.mounted ||
        generation != _nativeProfileSheetGeneration ||
        !identical(ref.read(apiServiceProvider), api) ||
        ref.read(currentUserProvider2)?.id != userId) {
      return;
    }
    // `refresh` keeps a request failure in the provider's state rather than
    // throwing, so an error or a missing value counts as a failed refresh too:
    // the page then fills in from the copy held instead of loading forever.
    final state = ref.read(accountProfileProvider);
    final profiles = ref.read(accountProfileProvider.notifier);
    final latest = api is ApiService
        ? profiles.profileOn(api.serverConfig.id)
        : state.value;
    final own = latest != null && latest.id == (shown?.id ?? userId);
    if (!own && latest != null && refreshed && !state.hasError) return;
    final held = own ? latest : shown;
    final profile = held == null ? null : profiles.withEdits(held);
    final bridge = NativeSheetBridge.instance;
    final l10n = _wordsNow(openedIn);
    Future<void> sayUnavailable() async {
      onState(NativeProfilePageState.unavailable);
      final page = buildNativeProfileUnavailableDetail(l10n);
      await bridge.applyDetailPatch(
        detailId: page.id,
        title: page.title,
        items: page.items,
        clearSubtitle: true,
      );
    }

    if (profile == null) return sayUnavailable();
    final name = profile.name.trim().isEmpty
        ? displayName
        : profile.name.trim();
    // Always, the same one too: a sheet asked for again while it is up keeps
    // what it was opened with, which may be no profile.
    final taken = await bridge.updateProfile(
      _nativeAccountProfileUser(
        ref,
        l10n: l10n,
        user: user,
        api: api,
        displayName: name,
        initials: initials,
        accountProfile: profile,
      ),
    );
    if (!taken) return sayUnavailable();
    onState(NativeProfilePageState.shown);
    await bridge.applyDetailPatch(
      detailId: NativeSheetRoutes.profile,
      title: nativeProfileTitle(l10n),
      items: const [],
      clearSubtitle: true,
      sections: buildNativeProfileDetailSections(
        l10n,
        displayName: name,
        accountProfile: profile,
      ),
    );
  }

  /// The app's words in the language of now, which may have changed in the sheet
  /// since it was [openedIn]. The opener's own context can lie above the app's
  /// localizations.
  AppLocalizations _wordsNow(AppLocalizations openedIn) {
    final app = NavigationService.context;
    return (app == null ? null : AppLocalizations.of(app)) ?? openedIn;
  }

  /// The signed-in account as the native Settings sheet shows and edits it.
  NativeProfileSheetUser _nativeAccountProfileUser(
    WidgetRef ref, {
    required AppLocalizations l10n,
    required dynamic user,
    required dynamic api,
    required String displayName,
    required String initials,
    required AccountMetadata? accountProfile,
  }) {
    // Open WebUI's grey stand-in is no photo: the card shows the initials on
    // a neutral disc instead, as the sidebar's profile button does.
    final image = accountProfile == null
        ? deriveUserProfileImage(user)
        : accountProfile.profileImageUrl;
    final avatarUrl = isDefaultProfileImageUrl(image)
        ? null
        : resolveUserProfileImageUrl(api, image);
    final avatarBytes = _decodeDataImage(avatarUrl);
    return NativeProfileSheetUser(
      displayName: displayName,
      email: settingsUserEmail(user) ?? l10n.noEmailLabel,
      initials: extractAvatarInitials(displayName),
      avatarUrl: avatarBytes == null ? avatarUrl : null,
      avatarBytes: avatarBytes,
      avatarHeaders: avatarUrl == null
          ? const {}
          : buildImageHeadersForUrlFromWidgetRef(ref, avatarUrl) ?? const {},
      bio: accountProfile?.bio,
      gender: accountProfile?.gender,
      dateOfBirth: accountProfile?.dateOfBirth,
      profileImageUrl: accountProfile?.profileImageUrl,
      refused: accountProfile == null
          ? null
          : ref.read(accountProfileProvider.notifier).refused,
    );
  }

  /// The words of the profile editors the sheet opens over its pages.
  NativeEditProfileSheetConfig _profileEditors(AppLocalizations l10n) =>
      NativeEditProfileSheetConfig(
        title: l10n.profileDetails,
        saveLabel: l10n.saveProfile,
        cancelLabel: l10n.cancel,
        okLabel: l10n.ok,
        footerText: l10n.accountSettingsSubtitle,
        nameLabel: l10n.name,
        nameRequiredMessage: l10n.nameRequired,
        customGenderRequiredMessage: l10n.customGenderRequired,
        bioLabel: l10n.bioLabel,
        bioHint: l10n.bioHint,
        genderLabel: l10n.genderLabel,
        genderPreferNotToSay: l10n.genderPreferNotToSay,
        genderMale: l10n.genderMale,
        genderFemale: l10n.genderFemale,
        genderCustom: l10n.genderCustom,
        customGenderLabel: l10n.customGenderLabel,
        customGenderHint: l10n.customGenderHint,
        birthDateLabel: l10n.birthDateLabel,
        selectBirthDateLabel: l10n.selectBirthDate,
        clearLabel: l10n.clear,
        uploadFromDeviceLabel: l10n.uploadFromDevice,
        useInitialsLabel: l10n.useInitials,
        removeAvatarLabel: l10n.removeAvatar,
        currentAvatarLabel: l10n.currentAvatar,
      );

  NativeProfileSheetConfig _buildNativeProfileSheetConfig({
    required BuildContext context,
    required WidgetRef ref,
    required AccountMetadata? accountProfile,
    required dynamic user,
    required dynamic api,
    required String displayName,
    required String initials,
    required NativeProfileRootAccount? rootAccount,
    required NativeProfileRootVisibility visibility,
    required NativeProfilePageState profileState,
    Uint8List? hermesAvatarBytes,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final card = readNativeAccountCard(ref.read, l10n, account: rootAccount);
    final sections = buildNativeProfileRootSections(
      l10n,
      account: rootAccount,
      visibility: visibility,
      card: (title: card.title, subtitle: card.subtitle),
      appLanguageTag: readNativeAppLanguageTag(ref.read),
      otherAccountCount: readNativeOtherAccountCount(ref.read),
      onlyHere: ref.read(keptOnlyHereProvider),
      messagesWait: readNativeMessagesWait(ref.read),
    );
    final supportItems = buildNativeSupportItems(l10n);
    // The native sheet lays itself out from [sections]; the flat lists are
    // its fallback when a payload carries none.
    final supportIds = {for (final item in supportItems) item.id};
    final menuItems = <NativeSheetItemConfig>[
      for (final section in sections)
        for (final item in section.items)
          if (!supportIds.contains(item.id)) item,
    ];

    return NativeProfileSheetConfig(
      profileMenuTitle: nativeSettingsTitle(l10n),
      // The account card draws this profile's avatar beside its own text,
      // so both name the same one.
      profile: switch (card.kind) {
        AccountCardKind.hermes => NativeProfileSheetUser(
          displayName: card.title,
          email: _hermesHostLabel(
            ref,
            fallback: l10n.hermesSelfHostedAgentLabel,
          ),
          initials: hermesConnectionInitials(card.title),
          avatarBytes: hermesAvatarBytes,
          avatarIsTemplate: true,
        ),
        AccountCardKind.direct => NativeProfileSheetUser(
          displayName: l10n.directConnectionsTitle,
          email: l10n.directConnectionsSubtitle,
          initials: l10n.directConnectionsTitle.characters.first.toUpperCase(),
        ),
        AccountCardKind.demo => NativeProfileSheetUser(
          displayName: card.title,
          email: card.subtitle ?? '',
          initials: card.title.characters.first.toUpperCase(),
        ),
        AccountCardKind.libreChat => NativeProfileSheetUser(
          displayName: card.title,
          email:
              ref.read(primaryUserProvider)?.email ??
              card.subtitle ??
              l10n.libreChatTitle,
          initials: card.title.characters.isEmpty
              ? 'L'
              : card.title.characters.first.toUpperCase(),
        ),
        AccountCardKind.openWebUi => _nativeAccountProfileUser(
          ref,
          l10n: l10n,
          user: user,
          api: api,
          displayName: displayName,
          initials: initials,
          accountProfile: accountProfile,
        ),
      },
      editProfileLabel: l10n.edit,
      editProfileSheet: _profileEditors(l10n),
      menuItems: menuItems,
      supportTitle: l10n.supportConduit,
      supportItems: supportItems,
      sections: sections,
      detailSheets: buildSettingsRootDetails(
        l10n,
        ref.read,
        hasOpenWebUiUser: user != null,
        displayName: displayName,
        accountProfile: accountProfile,
        profileState: profileState,
      ),
    );
  }

  /// Header subtitle for the Hermes-only profile sheet: the configured agent's
  /// host, falling back to a generic label.
  String _hermesHostLabel(WidgetRef ref, {required String fallback}) {
    final baseUrl = ref.read(hermesConfigProvider).baseUrl;
    final host = Uri.tryParse(baseUrl)?.host;
    return host != null && host.isNotEmpty ? host : fallback;
  }
}

/// A `data:image` URL's bytes, kept for the last few decoded.
final LinkedHashMap<String, Uint8List> _dataImageBytesCache =
    LinkedHashMap<String, Uint8List>();

Uint8List? _decodeDataImage(String? dataUrl) {
  if (dataUrl == null || !dataUrl.startsWith('data:image')) {
    return null;
  }
  final cached = _dataImageBytesCache.remove(dataUrl);
  if (cached != null) {
    _dataImageBytesCache[dataUrl] = cached;
    return cached;
  }
  try {
    final commaIndex = dataUrl.indexOf(',');
    if (commaIndex == -1) return null;
    final encodedLength = dataUrl.length - commaIndex - 1;
    final maximumBase64Length =
        ((_sidebarAvatarMaximumEncodedBytes + 2) ~/ 3) * 4;
    if (encodedLength > maximumBase64Length) return null;
    final decoded = base64Decode(dataUrl.substring(commaIndex + 1));
    if (decoded.lengthInBytes > _sidebarAvatarMaximumEncodedBytes) {
      return null;
    }
    _dataImageBytesCache[dataUrl] = decoded;
    while (_dataImageBytesCache.length > 4) {
      _dataImageBytesCache.remove(_dataImageBytesCache.keys.first);
    }
    return decoded;
  } catch (_) {
    return null;
  }
}

/// Search field used as the sidebar adaptive app bar leading widget.
class SidebarSearchAppBarLeading extends ConsumerWidget {
  const SidebarSearchAppBarLeading({
    super.key,
    required this.hintText,
    required this.maxWidth,
  });

  final String hintText;
  final double maxWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.watch(sidebarSearchFieldControllerProvider);
    final focusNode = ref.watch(sidebarSearchFieldFocusNodeProvider);
    final resolvedMaxWidth = maxWidth.clamp(0.0, double.infinity).toDouble();

    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: resolvedMaxWidth),
      child: ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) {
          return SidebarSearchFocusScope(
            child: MediaQuery.withClampedTextScaling(
              maxScaleFactor: ConduitGlassSearchField.barMaxTextScaleFactor,
              child: ConduitGlassSearchField(
                controller: controller,
                focusNode: focusNode,
                hintText: hintText,
                onChanged: (_) {},
                query: value.text,
                onClear: () => controller.clear(),
              ),
            ),
          );
        },
      ),
    );
  }
}
