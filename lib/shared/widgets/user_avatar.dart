import 'dart:convert';
import 'dart:typed_data';

import 'package:cached_network_image_ce/cached_network_image.dart';
import 'package:conduit/core/network/image_header_utils.dart';
import 'package:conduit/core/network/self_signed_image_cache_manager.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:conduit_core/utils/profile_avatar.dart'
    show extractAvatarInitials;
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../services/raster_media_policy.dart';
import '../services/brand_service.dart';
import '../theme/theme_extensions.dart';

typedef AvatarWidgetBuilder = Widget Function(
  BuildContext context,
  double size,
);

class AvatarImage extends ConsumerWidget {
  final double size;
  final String? imageUrl;
  final BorderRadius? borderRadius;
  final Color? tintColor;
  final AvatarWidgetBuilder fallbackBuilder;
  final AvatarWidgetBuilder? placeholderBuilder;

  const AvatarImage({
    super.key,
    required this.size,
    required this.fallbackBuilder,
    this.imageUrl,
    this.borderRadius,
    this.tintColor,
    this.placeholderBuilder,
  });

  BorderRadius get _radius => borderRadius ?? BorderRadius.circular(size / 2);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final url = imageUrl?.trim();
    if (url == null || url.isEmpty) {
      return fallbackBuilder(context, size);
    }
    final decodeTarget = RasterMediaPolicy.forBox(
      context,
      profile: RasterDecodeProfile.avatar,
      logicalWidth: size,
      logicalHeight: size,
    );

    if (url.startsWith('asset:')) {
      final assetName = url.substring('asset:'.length);
      if (assetName.isEmpty) return fallbackBuilder(context, size);
      return ClipRRect(
        borderRadius: _radius,
        child: Image(
          image: RasterMediaPolicy.resizeProvider(
            AssetImage(assetName),
            decodeTarget,
          ),
          width: size,
          height: size,
          fit: BoxFit.cover,
          color: tintColor,
          colorBlendMode: BlendMode.srcIn,
          errorBuilder: (context, error, stackTrace) =>
              fallbackBuilder(context, size),
        ),
      );
    }

    if (url.startsWith('data:image')) {
      final content = _decodeDataImage(url);
      if (content != null) {
        return ClipRRect(
          borderRadius: _radius,
          child: Image(
            image: RasterMediaPolicy.resizeProvider(
              MemoryImage(content),
              decodeTarget,
            ),
            width: size,
            height: size,
            fit: BoxFit.cover,
            errorBuilder: (context, error, stackTrace) =>
                fallbackBuilder(context, size),
          ),
        );
      }
      return fallbackBuilder(context, size);
    }

    // Credentials and the Conduit identity are scoped to the configured
    // server; profile-image fields may contain external URLs.
    final headers = buildImageHeadersForUrlFromWidgetRef(ref, url);
    final cacheKey = buildImageCacheKeyForUrlFromWidgetRef(ref, url);

    final cacheManager = ref.watch(selfSignedImageCacheManagerProvider);

    return ClipRRect(
      borderRadius: _radius,
      child: Image(
        image: RasterMediaPolicy.resizeProvider(
          CachedNetworkImageProvider(
            url,
            cacheKey: cacheKey,
            cacheManager: cacheManager,
            headers: headers,
          ),
          decodeTarget,
        ),
        width: size,
        height: size,
        fit: BoxFit.cover,
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          return wasSynchronouslyLoaded || frame != null
              ? child
              : (placeholderBuilder ?? _defaultPlaceholder)(context, size);
        },
        errorBuilder: (context, error, stackTrace) =>
            fallbackBuilder(context, size),
      ),
    );
  }

  AvatarWidgetBuilder get _defaultPlaceholder => (context, size) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      color: context.conduitTheme.surfaceContainer.withValues(alpha: 0.35),
      child: SizedBox(
        width: size * 0.35,
        height: size * 0.35,
        child: AdaptiveProgressIndicator(
          strokeWidth: 2,
          color: context.conduitTheme.buttonPrimary,
        ),
      ),
    );
  };

  Uint8List? _decodeDataImage(String dataUrl) {
    try {
      final commaIndex = dataUrl.indexOf(',');
      if (commaIndex == -1) return null;
      final base64Data = dataUrl.substring(commaIndex + 1);
      return base64Decode(base64Data);
    } catch (_) {
      return null;
    }
  }
}

class UserAvatar extends StatelessWidget {
  final double size;
  final String? imageUrl;

  /// The name whose initials show without a picture.
  final String? fallbackText;

  /// Shown instead of [fallbackText]'s, for a name with its own rule.
  final String? initials;

  const UserAvatar({
    super.key,
    required this.size,
    this.imageUrl,
    this.fallbackText,
    this.initials,
  });

  @override
  Widget build(BuildContext context) {
    final name = fallbackText;
    return AvatarImage(
      size: size,
      imageUrl: imageUrl,
      fallbackBuilder: (context, size) => BrandService.createBrandAvatar(
        size: size,
        initials:
            initials ?? (name == null ? null : extractAvatarInitials(name)),
        context: context,
      ),
    );
  }
}
