import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/external_link_launcher.dart';
import '../../../shared/utils/server_file_share.dart';
import '../../../shared/widgets/skeleton_loader.dart';

import 'package:conduit_core/features/chat/attachments/known_files.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart'
    show isDeviceDocumentId;
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';

import 'enhanced_image_attachment.dart';
import 'enhanced_video_attachment.dart';

class EnhancedAttachment extends ConsumerStatefulWidget {
  final String attachmentId;

  /// What the message says of the file (its name, its size). It shows until
  /// the server has answered, and when the server can't.
  final Object? file;
  final bool isMarkdownFormat;
  final BoxConstraints? constraints;
  final bool isUserMessage;
  final bool disableAnimation;

  const EnhancedAttachment({
    super.key,
    required this.attachmentId,
    this.file,
    this.isMarkdownFormat = false,
    this.constraints,
    this.isUserMessage = false,
    this.disableAnimation = false,
  });

  @override
  ConsumerState<EnhancedAttachment> createState() => _EnhancedAttachmentState();
}

class _EnhancedAttachmentState extends ConsumerState<EnhancedAttachment> {
  /// The server's answer.
  Map<String, dynamic>? _fileInfo;

  /// What an earlier one said the file is.
  KnownFile? _knownAs;
  bool _isLoading = true;
  bool _failed = false;

  /// What the message says of the file: its own words, and the server's record
  /// it may carry.
  List<Map<String, dynamic>> get _known => [
    if (widget.file case final Map<dynamic, dynamic> file) ...[
      Map<String, dynamic>.from(file),
      if (file['file'] case final Map<dynamic, dynamic> record)
        Map<String, dynamic>.from(record),
    ],
  ];

  /// Set for a web page or a video on the web, which is no file.
  WebReference? get _reference => webReferenceOf({
    'url': widget.attachmentId,
    ..._known.firstOrNull ?? const <String, dynamic>{},
  });

  /// The name the row shows.
  String? get _name => chatFileName(_fileInfo) ?? chatFileName(widget.file);

  /// The name the file has when it is given to another app: its own, whose
  /// ending says what it is, before the one it shows by.
  String get _sharedName => [?_fileInfo, ..._known]
      .map((record) => '${record['filename'] ?? record['name'] ?? ''}')
      .firstWhere((name) => name.isNotEmpty, orElse: () => _name ?? 'file');

  int? get _size => [?_fileInfo, ..._known].map(_sizeOf).nonNulls.firstOrNull;

  /// Whether the name can show before the server has answered. A picture's or
  /// a video's place is kept for what is drawn there.
  bool get _namedAlready =>
      _name != null &&
      !_known.any(
        (record) =>
            isImageFile(record) ||
            isImageFileRecord(record) ||
            _isVideoFile(record),
      );

  @override
  void initState() {
    super.initState();
    _resolveType();
  }

  Future<void> _resolveType() async {
    try {
      // Data URL for images – short-circuit to image widget
      if (widget.attachmentId.startsWith('data:image/')) {
        if (!mounted) return;
        setState(() {
          _isLoading = false;
          _fileInfo = {'mime': 'image/inline'};
        });
        return;
      }
      if (isDeviceDocumentId(widget.attachmentId) || _reference != null) {
        _isLoading = false;
        return;
      }

      final api = ref.read(apiServiceProvider);
      if (api is! ApiService) {
        _isLoading = false;
        _failed = _name == null;
        return;
      }

      final known = ref.read(knownFilesProvider);
      _knownAs = known[widget.attachmentId];
      if (_knownAs == null) {
        // A chat opened right as the app starts: still before it is on screen.
        unawaited(
          known.ready.then((_) {
            final kind = known[widget.attachmentId];
            if (mounted && kind != null) setState(() => _knownAs = kind);
          }),
        );
      }
      final info = Map<String, dynamic>.from(
        await api.getFileInfo(widget.attachmentId),
      );
      if (!mounted) return;
      setState(() {
        _fileInfo = info;
        _isLoading = false;
      });
      unawaited(known.note(widget.attachmentId, _kindOf(info)));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        // A tap can have failed before this did.
        _failed = _failed || _name == null;
        _isLoading = false;
      });
    }
  }

  // The Files API returns the type under `meta.content_type`.
  String? _contentTypeOf(Map<String, dynamic>? info) {
    final meta = info?['meta'];
    return ((meta is Map ? meta['content_type'] : null) ??
            info?['content_type'] ??
            info?['mime'])
        ?.toString();
  }

  bool _isVideoFile(Map<String, dynamic>? info) {
    if (info == null) return false;
    return isVideoFile({...info, 'content_type': _contentTypeOf(info)});
  }

  /// What the file is by the server's answer, once that is [_fileInfo].
  KnownFile _kindOf(Map<String, dynamic> info) {
    // A declared video type wins over an image extension.
    if (isImageFileRecord(info)) return KnownFile.picture;
    if (_isVideoFile(info)) {
      return (_sizeOf(info) ?? 0) > 0
          ? KnownFile.videoWithDetails
          : KnownFile.video;
    }
    return _size != null || (_name ?? '').contains('.')
        ? KnownFile.fileWithDetails
        : KnownFile.file;
  }

  int? _sizeOf(Map<dynamic, dynamic> info) {
    final meta = info['meta'];
    final size = (meta is Map ? meta['size'] : null) ?? info['size'];
    return size is num ? size.toInt() : null;
  }

  Future<void> _shareFile() async {
    if (!mounted) return;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    if (_failed) setState(() => _failed = false);
    try {
      await shareServerFile(
        read: () => api.getFileContent(widget.attachmentId),
        fileId: widget.attachmentId,
        name: _sharedName,
        stillOpen: () =>
            mounted && identical(ref.read(apiServiceProvider), api),
        shareOrigin: shareOriginOf(context),
      );
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    }
  }

  String _fileIconFor(String filename) {
    final lower = filename.toLowerCase();
    String ext = '';
    final parts = lower.split('.');
    if (parts.length > 1) ext = parts.last;
    if (['pdf', 'doc', 'docx'].contains(ext)) return '📄';
    if (['xls', 'xlsx'].contains(ext)) return '📊';
    if (['ppt', 'pptx'].contains(ext)) return '📊';
    if (['jpg', 'jpeg', 'png', 'gif', 'webp'].contains(ext)) return '🖼️';
    if (['js', 'ts', 'py', 'dart', 'java', 'cpp'].contains(ext)) return '💻';
    if (['html', 'css', 'json', 'xml'].contains(ext)) return '🌐';
    if (['zip', 'rar', '7z', 'tar', 'gz'].contains(ext)) return '📦';
    if (['mp3', 'wav', 'flac', 'm4a'].contains(ext)) return '🎵';
    if (['mp4', 'avi', 'mov', 'mkv'].contains(ext)) return '🎬';
    return '📎';
  }

  Widget _buildLoadingState(BuildContext context) {
    final maxWidth = widget.constraints?.maxWidth;
    final maxHeight = widget.constraints?.maxHeight;
    final hasPreviewSizedConstraints =
        widget.isUserMessage &&
        maxWidth != null &&
        maxWidth.isFinite &&
        maxHeight != null &&
        maxHeight.isFinite &&
        maxHeight > 80;
    final resolvedWidth = maxWidth != null && maxWidth.isFinite
        ? maxWidth
        : 160.0;
    final resolvedHeight = hasPreviewSizedConstraints
        ? maxHeight.clamp(90.0, 220.0).toDouble()
        : 84.0;
    final theme = context.conduitTheme;
    final borderRadius = BorderRadius.circular(AppBorderRadius.md);

    return Container(
      key: const ValueKey('attachment-loading'),
      width: resolvedWidth,
      height: resolvedHeight,
      constraints: widget.constraints,
      decoration: BoxDecoration(
        color: theme.cardBackground,
        borderRadius: borderRadius,
        border: Border.all(
          color: theme.textPrimary.withValues(alpha: 0.1),
          width: BorderWidth.regular,
        ),
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: SkeletonLoader(
          borderRadius: borderRadius,
          baseColor: theme.shimmerBase.withValues(
            alpha: hasPreviewSizedConstraints ? 0.9 : 0.75,
          ),
          highlightColor: theme.shimmerHighlight.withValues(
            alpha: hasPreviewSizedConstraints ? 1.0 : 0.85,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final kind = _fileInfo == null ? _knownAs : _kindOf(_fileInfo!);
    if (_isLoading && kind == null && !_namedAlready) {
      return _buildLoadingState(context);
    }

    final l10n = AppLocalizations.of(context)!;
    final name = _name;
    // As tall as its words need: they grow with the text size.
    final cardConstraints = widget.constraints?.copyWith(
      maxHeight: double.infinity,
    );
    if (_failed && name == null && kind == null) {
      return Container(
        constraints: cardConstraints,
        padding: const EdgeInsets.all(Spacing.sm),
        decoration: BoxDecoration(
          color: context.conduitTheme.surfaceContainer,
          borderRadius: BorderRadius.circular(AppBorderRadius.md),
          border: Border.all(
            color: context.conduitTheme.error.withValues(alpha: 0.3),
            width: BorderWidth.regular,
          ),
        ),
        child: Text(
          l10n.attachmentLoadFailed,
          style: AppTypography.labelMediumStyle.copyWith(
            color: context.conduitTheme.error,
          ),
        ),
      );
    }

    // Image: delegate to existing image widget for consistency.
    if (kind == KnownFile.picture) {
      return EnhancedImageAttachment(
        attachmentId: widget.attachmentId,
        isMarkdownFormat: widget.isMarkdownFormat,
        constraints: widget.constraints,
        isUserMessage: widget.isUserMessage,
        disableAnimation: widget.disableAnimation,
      );
    }

    // Video: play inline instead of showing a download-only card.
    if (kind == KnownFile.video || kind == KnownFile.videoWithDetails) {
      return EnhancedVideoAttachment(
        key: ValueKey('att_video_${widget.attachmentId}'),
        attachmentId: widget.attachmentId,
        constraints: widget.constraints,
        filenameHint:
            (_fileInfo?['filename'] ?? _fileInfo?['name'])?.toString() ??
            name ??
            l10n.file,
        contentType: _contentTypeOf(_fileInfo),
        sizeBytes: _sizeOf(_fileInfo ?? const {}),
        sizeComes: _fileInfo == null && kind == KnownFile.videoWithDetails,
      );
    }

    final reference = _reference;
    final keptHere = isDeviceDocumentId(widget.attachmentId);
    // In the one line there is, where the file is known to have no other.
    final failsAsName =
        _failed && name == null && kind == KnownFile.file;
    final filename = failsAsName
        ? l10n.attachmentLoadFailed
        : reference?.title ?? name ?? (keptHere ? l10n.document : l10n.file);
    final size = _size;
    final sizeLabel = size == null ? null : _formatSize(size);
    final lowerName = filename.toLowerCase();
    final fileExtension = reference == null && lowerName.contains('.')
        ? lowerName.split('.').last
        : '';
    final List<String> metaParts = [?reference?.address?.host];
    if (fileExtension.isNotEmpty) {
      metaParts.add('.${fileExtension.toUpperCase()}');
    }
    if (sizeLabel != null) {
      metaParts.add(sizeLabel);
    }
    final metaLabel = metaParts.join(' • ');

    final card = Container(
      constraints: cardConstraints,
      padding: const EdgeInsets.all(Spacing.md),
      decoration: BoxDecoration(
        color: context.conduitTheme.cardBackground,
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
        border: Border.all(
          color: context.conduitTheme.textPrimary.withValues(alpha: 0.12),
          width: BorderWidth.regular,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            reference == null ? _fileIconFor(filename) : '🔗',
            style: AppTypography.headlineLargeStyle,
          ),
          const SizedBox(width: Spacing.sm),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  filename,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.labelStyle.copyWith(
                    color: failsAsName
                        ? context.conduitTheme.error
                        : context.conduitTheme.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (_failed && !failsAsName)
                  Text(
                    l10n.attachmentLoadFailed,
                    maxLines: kind == null ? null : 1,
                    overflow: kind == null ? null : TextOverflow.ellipsis,
                    style: AppTypography.labelMediumStyle.copyWith(
                      color: context.conduitTheme.error,
                    ),
                  )
                else if (metaLabel.isNotEmpty ||
                    _fileInfo == null && kind == KnownFile.fileWithDetails)
                  Text(
                    metaLabel,
                    style: AppTypography.labelMediumStyle.copyWith(
                      color: context.conduitTheme.textSecondary.withValues(
                        alpha: 0.7,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );

    if (reference != null) {
      final address = reference.address;
      return Semantics(
        container: true,
        link: address != null,
        label: {filename, ?address?.host}.join(', '),
        excludeSemantics: true,
        onTap: address == null ? null : () => _open(address),
        child: GestureDetector(
          onTap: address == null ? null : () => _open(address),
          child: card,
        ),
      );
    }

    if (keptHere || ref.watch(apiServiceProvider) == null) {
      return Semantics(
        container: true,
        label: {filename, l10n.document, ?sizeLabel}.join(', '),
        excludeSemantics: true,
        child: card,
      );
    }

    return Semantics(
      button: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () async {
          await ConduitHaptics.mediumImpact();
          await _shareFile();
        },
        child: card,
      ),
    );
  }

  void _open(Uri address) =>
      launchExternalLink('$address', scope: 'chat/attachment');

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
  }
}
