import 'package:conduit/shared/utils/server_said_text.dart';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';


import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show ComposerDraftContext, composerDraftContextProvider;
import 'package:conduit_core/features/chat/providers/open_edits.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatSendNotSent,
        ChatSendOwner,
        HermesTurnRefused,
        HermesTurnStopped,
        LibreChatReplyRunningException,
        captureChatSendOwner,
        chatMessagesProvider,
        chatSendChatIsOpen;
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/file_type_utils.dart';
import '../../../shared/utils/locale_display_formatters.dart';
import '../../../shared/widgets/markdown/renderer/reading_direction.dart';

import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart'
    show isFileOnNoServer;
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/features/chat/utils/message_targeting.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';

import '../providers/unsent_edits_provider.dart';
import '../../notes/utils/note_from_chat.dart';
import 'chat_backend_not_ready_notice.dart';
import 'chat_send_flight.dart';
import 'earlier_messages_question.dart';
import 'hermes_files_refused_notice.dart';
import 'hermes_turn_refused_notice.dart';
import 'context_compaction_line.dart';
import 'enhanced_attachment.dart';
import 'enhanced_image_attachment.dart';
import 'image_gallery_scope.dart';
import 'not_sent_notice.dart';

part 'user_message_bubble_not_sent.dart';

// Pre-compiled regex for extracting file IDs from URLs (performance optimization)
// Handles both /api/v1/files/{id} and /api/v1/files/{id}/content formats
final _fileIdPattern = RegExp(r'/api/v1/files/([^/]+)(?:/content)?$');

class _UserFilePartitions {
  const _UserFilePartitions({
    required this.imageFiles,
    required this.noteFiles,
    required this.libraryFiles,
    required this.localReferenceFiles,
    required this.nonImageFiles,
  });

  final List<dynamic> imageFiles;
  final List<dynamic> noteFiles;
  final List<LibraryAttachment> libraryFiles;
  final List<dynamic> localReferenceFiles;
  final List<dynamic> nonImageFiles;

  bool get hasRenderableFiles =>
      imageFiles.isNotEmpty ||
      noteFiles.isNotEmpty ||
      localReferenceFiles.isNotEmpty ||
      nonImageFiles.isNotEmpty;
}

/// The user was asked whether an edit may go, and said no: the editor opens
/// again with its words.
enum _SaidNo { instance }

class UserMessageBubble extends ConsumerStatefulWidget {
  final dynamic message;
  final bool isUser;
  final bool isStreaming;
  final String? modelName;
  final VoidCallback? onCopy;
  /// Deletes the message; null where messages cannot be deleted.
  final VoidCallback? onDelete;

  /// Another user's chat (shared folder): only copy is offered.
  final bool readOnly;

  /// Whether the message may be edited and sent again. False in a coding
  /// agent's chat, which only a new message continues.
  final bool allowsEdit;
  final VoidCallback? onEdit;
  final VoidCallback? onRegenerate;

  /// The message was edited and is asked again: the ids of the question and
  /// its answer, both in the transcript.
  final void Function(String question, String answer)? onAskedAgain;
  final VoidCallback? onLike;
  final VoidCallback? onDislike;

  const UserMessageBubble({
    super.key,
    required this.message,
    required this.isUser,
    this.isStreaming = false,
    this.modelName,
    this.onCopy,
    this.onDelete,
    this.onEdit,
    this.onRegenerate,
    this.onAskedAgain,
    this.onLike,
    this.onDislike,
    this.readOnly = false,
    this.allowsEdit = true,
  });

  @override
  ConsumerState<UserMessageBubble> createState() => _UserMessageBubbleState();
}

class _UserMessageBubbleState extends ConsumerState<UserMessageBubble> {
  bool _isEditing = false;
  late final TextEditingController _editController;
  final FocusNode _editFocusNode = FocusNode();
  List<dynamic>? _lastPartitionedFiles;
  _UserFilePartitions? _lastFilePartitions;

  /// The account and chat the open editor's text is typed in.
  ChatSendOwner? _editedIn;

  /// The held edit the open editor shows.
  UnsentEdit? _shown;
  ProviderSubscription<Object?>? _heldEdit;
  ProviderSubscription<Object?>? _openEdit;

  /// Where what is typed is kept, and the words that are there, or that the
  /// editor opened with.
  ComposerDraftContext? _keptIn;
  String _known = '';

  @override
  void initState() {
    super.initState();
    _editController = TextEditingController(
      text: widget.message?.content ?? '',
    )..addListener(_keepTyped);
    _followHeldEdit();
  }

  @override
  void didUpdateWidget(UserMessageBubble oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.message?.id != widget.message?.id) _followHeldEdit();
  }

  void _followHeldEdit() {
    _heldEdit?.close();
    _heldEdit = ref.listenManual(
      unsentEditProvider(_messageId),
      (_, _) => _showHeldEdit(),
      fireImmediately: true,
    );
    _openEdit?.close();
    _openEdit = ref.listenManual(
      openChatEditsProvider.select((edits) => edits.containsKey(_messageId)),
      (_, _) => _showHeldEdit(),
      fireImmediately: true,
    );
  }

  void _keepTyped() {
    final (kept, editedIn) = (_keptIn, _editedIn);
    final words = _editController.text;
    if (!_isEditing || kept == null || editedIn == null || words == _known) {
      return;
    }
    _known = words;
    // Its chat can have another id by now.
    final box = chatSendChatIsOpen(ref, editedIn)
        ? ref.read(composerDraftContextProvider)
        : kept;
    _keptIn = box;
    ref.read(openEditsProvider.notifier).type(box, _messageId, words);
  }

  /// What was typed here in the chat that is open, and not saved.
  String? get _typedBefore {
    final words = _typedLast;
    return words == widget.message.content ? null : words;
  }

  /// The same, also where that is the message as it was: newer than a refused edit.
  String? get _typedLast {
    if (widget.readOnly || !widget.allowsEdit) return null;
    final edit = ref.read(openChatEditsProvider)[_messageId];
    return edit == null || edit.saving ? null : edit.words;
  }

  String get _messageId => widget.message?.id?.toString() ?? '';

  /// Opens the editor with the words of an edit of this message that was not
  /// sent, and says why. The editor that saved it keeps what is in it, and
  /// closes once the edit is no longer held for the chat that is open. What is
  /// typed in one chat never shows in another that reuses this row.
  void _showHeldEdit() {
    if (!_isEditing &&
        ref.read(unsentEditProvider(_messageId)) == null &&
        _typedBefore == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final held = ref.read(unsentEditProvider(_messageId));
      final editedIn = _editedIn;
      if (_isEditing &&
          (_shown != null &&
                  (held?.edit != _shown || (held?.shown ?? false)) ||
              editedIn != null && !chatSendChatIsOpen(ref, editedIn))) {
        setState(() {
          _shown = null;
          _isEditing = false;
        });
        _editFocusNode.unfocus();
      }
      if (held == null && !_isEditing) {
        if (_typedBefore case final words?) _openEditor(words, focus: false);
      }
      final refusal = held?.refusal;
      if (held == null || refusal == null) return;
      final edit = held.edit;
      if (_shown == null) {
        _shown = edit;
        // One opened since the edit was shown keeps what is typed in it.
        // What was typed since it was sent is newer than what was refused.
        if (!_isEditing) {
          _openEditor(_typedLast ?? edit.words, focus: !edit.told);
        }
      }
      if (edit.told) return;
      edit.told = true;
      _sayNotSent(refusal);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _openEditor(String words, {bool focus = true}) {
    setState(() {
      _isEditing = true;
      _editedIn = captureChatSendOwner(ref);
      _keptIn = ref.read(composerDraftContextProvider);
      _known = words;
      _editController.value = TextEditingValue(
        text: words,
        selection: TextSelection.collapsed(offset: words.length),
      );
    });
    if (focus) _focusEditor();
  }

  /// Once the editor is built.
  void _focusEditor() {
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (mounted && _isEditing) _editFocusNode.requestFocus();
      })
      ..ensureVisualUpdate();
  }

  Widget _buildUserAttachmentImages() {
    if (widget.message.attachmentIds == null ||
        widget.message.attachmentIds!.isEmpty) {
      return const SizedBox.shrink();
    }

    final imageCount = widget.message.attachmentIds!.length;

    return _buildImageLayout(imageCount);
  }

  Widget _buildUserFileImages(_UserFilePartitions partitions) {
    final imageFiles = partitions.imageFiles;
    final noteFiles = partitions.noteFiles;
    final localReferenceFiles = partitions.localReferenceFiles;
    final nonImageFiles = partitions.nonImageFiles;

    final widgets = <Widget>[];

    // Add images first
    if (imageFiles.isNotEmpty) {
      widgets.add(
        ImageGalleryScope(
          items: _imageViewerItems(imageFiles),
          child: _buildFileImageLayout(imageFiles, imageFiles.length),
        ),
      );
    }

    // Add non-image files
    if (noteFiles.isNotEmpty) {
      if (widgets.isNotEmpty) {
        widgets.add(const SizedBox(height: Spacing.xs));
      }
      widgets.add(_buildUserNoteFiles(noteFiles));
    }

    if (localReferenceFiles.isNotEmpty) {
      if (widgets.isNotEmpty) {
        widgets.add(const SizedBox(height: Spacing.xs));
      }
      widgets.add(_buildHermesLocalReferenceFiles(localReferenceFiles));
    }

    if (nonImageFiles.isNotEmpty) {
      if (widgets.isNotEmpty) {
        widgets.add(const SizedBox(height: Spacing.xs));
      }
      widgets.add(_buildUserNonImageFiles(nonImageFiles));
    }

    if (widgets.isEmpty) {
      return const SizedBox.shrink();
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: widgets,
    );
  }

  bool _isRenderableNoteAttachment(dynamic file) {
    if (file is! Map) {
      return false;
    }
    return file['type'] == 'note';
  }

  _UserFilePartitions? _currentFilePartitions() {
    final files = widget.message.files;
    if (files is! List || files.isEmpty) {
      return null;
    }
    return _partitionUserFiles(files);
  }

  _UserFilePartitions _partitionUserFiles(List<dynamic> files) {
    if (identical(_lastPartitionedFiles, files) &&
        _lastFilePartitions != null) {
      return _lastFilePartitions!;
    }

    final imageFiles = <dynamic>[];
    final noteFiles = <dynamic>[];
    final libraryFiles = <LibraryAttachment>[];
    final localReferenceFiles = <dynamic>[];
    final nonImageFiles = <dynamic>[];

    for (final file in files) {
      if (file is! Map) {
        continue;
      }
      if (_isRenderableNoteAttachment(file)) {
        noteFiles.add(file);
        continue;
      }
      // A canvas, artifact, chat or knowledge base: its id is the item's,
      // never a file to load.
      if (isLibraryAttachment(file)) {
        if (libraryAttachmentOf(file) case final item?) libraryFiles.add(item);
        continue;
      }
      // These descriptors intentionally contain metadata only. Classify them
      // before MIME/URL handling so even an image content type or malformed URL
      // can never reach a network-backed attachment widget.
      if (isFileOnNoServer(file)) {
        localReferenceFiles.add(file);
        continue;
      }
      // A LibreChat document stays on its server, which the Open WebUI file
      // card cannot ask about: it shows by its name and size.
      if (file['libreChatFileId'] != null && !isImageFile(file)) {
        localReferenceFiles.add(file);
        continue;
      }

      final fileUrl = getFileUrl(file);
      if (fileUrl == null) {
        continue;
      }
      if (isImageFile(file)) {
        imageFiles.add(file);
      } else {
        nonImageFiles.add(file);
      }
    }

    final partitions = _UserFilePartitions(
      imageFiles: imageFiles,
      noteFiles: noteFiles,
      libraryFiles: libraryFiles,
      localReferenceFiles: localReferenceFiles,
      nonImageFiles: nonImageFiles,
    );
    _lastPartitionedFiles = files;
    _lastFilePartitions = partitions;
    return partitions;
  }

  /// Lets the full-screen viewer page through this message's images.
  List<ImageViewerItem> _imageViewerItems(List<dynamic> imageFiles) => [
    for (final file in imageFiles)
      if (getFileUrl(file) case final url?)
        ImageViewerItem(attachmentId: url, httpHeaders: _headersForFile(file)),
  ];

  Widget _buildFileImageLayout(List<dynamic> imageFiles, int imageCount) {
    if (imageCount == 1) {
      final file = imageFiles[0];
      final imageUrl = getFileUrl(file);
      if (imageUrl == null) return const SizedBox.shrink();
      return Row(
        key: ValueKey('user_file_single_$imageUrl'),
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(
                AppBorderRadius.messageBubble,
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(
                AppBorderRadius.messageBubble,
              ),
              child: RepaintBoundary(
                child: EnhancedImageAttachment(
                  attachmentId: imageUrl,
                  isUserMessage: true,
                  isMarkdownFormat: false,
                  constraints: const BoxConstraints(
                    maxWidth: 280,
                    maxHeight: 350,
                  ),
                  disableAnimation: widget.isStreaming,
                  httpHeaders: _headersForFile(file),
                ),
              ),
            ),
          ),
        ],
      );
    } else if (imageCount == 2) {
      return Row(
        key: ValueKey(
          'user_file_double_${imageFiles.map((e) => e['url']).join('_')}',
        ),
        mainAxisAlignment: MainAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: imageFiles.asMap().entries.map((entry) {
                final index = entry.key;
                final file = entry.value;
                final imageUrl = getFileUrl(file);
                if (imageUrl == null) return const SizedBox.shrink();
                return Padding(
                  padding: EdgeInsets.only(left: index == 0 ? 0 : Spacing.xs),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(
                        AppBorderRadius.messageBubble,
                      ),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(
                        AppBorderRadius.messageBubble,
                      ),
                      child: RepaintBoundary(
                        child: EnhancedImageAttachment(
                          key: ValueKey('user_file_attachment_$imageUrl'),
                          attachmentId: imageUrl,
                          isUserMessage: true,
                          isMarkdownFormat: false,
                          constraints: const BoxConstraints(
                            maxWidth: 135,
                            maxHeight: 180,
                          ),
                          disableAnimation: widget.isStreaming,
                          httpHeaders: _headersForFile(file),
                        ),
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ],
      );
    } else {
      return Row(
        key: ValueKey(
          'user_file_grid_${imageFiles.map((e) => e['url']).join('_')}',
        ),
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Flexible(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 280),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: Spacing.xs,
                runSpacing: Spacing.xs,
                children: imageFiles.map((file) {
                  final imageUrl = getFileUrl(file);
                  if (imageUrl == null) return const SizedBox.shrink();
                  return Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AppBorderRadius.md),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(AppBorderRadius.md),
                      child: RepaintBoundary(
                        child: EnhancedImageAttachment(
                          key: ValueKey('user_file_grid_attachment_$imageUrl'),
                          attachmentId: imageUrl,
                          isUserMessage: true,
                          isMarkdownFormat: false,
                          constraints: BoxConstraints(
                            maxWidth: imageCount == 3 ? 135 : 90,
                            maxHeight: imageCount == 3 ? 135 : 90,
                          ),
                          disableAnimation: widget.isStreaming,
                          httpHeaders: _headersForFile(file),
                        ),
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
        ],
      );
    }
  }

  Widget _buildImageLayout(int imageCount) {
    // [message] is dynamic for legacy hydration compatibility. Normalize the
    // ids before iterating so collection transforms produce List<Widget>
    // instead of a runtime List<dynamic>.
    final attachmentIds = List<String>.from(
      widget.message.attachmentIds as Iterable,
    );

    if (imageCount == 1) {
      // Single image - larger display
      return Row(
        key: ValueKey('user_single_${attachmentIds[0]}'),
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(
                AppBorderRadius.messageBubble,
              ),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(
                AppBorderRadius.messageBubble,
              ),
              child: EnhancedAttachment(
                attachmentId: attachmentIds[0],
                isUserMessage: true,
                constraints: const BoxConstraints(
                  maxWidth: 280,
                  maxHeight: 350,
                ),
                disableAnimation: widget.isStreaming,
              ),
            ),
          ),
        ],
      );
    } else if (imageCount == 2) {
      // Two images side by side
      return Row(
        key: ValueKey('user_double_${attachmentIds.join('_')}'),
        mainAxisAlignment: MainAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: attachmentIds.asMap().entries.map<Widget>((entry) {
                final index = entry.key;
                final attachmentId = entry.value;
                return Padding(
                  padding: EdgeInsets.only(left: index == 0 ? 0 : Spacing.xs),
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(
                        AppBorderRadius.messageBubble,
                      ),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(
                        AppBorderRadius.messageBubble,
                      ),
                      child: EnhancedAttachment(
                        key: ValueKey('user_attachment_$attachmentId'),
                        attachmentId: attachmentId,
                        isUserMessage: true,
                        constraints: const BoxConstraints(
                          maxWidth: 135,
                          maxHeight: 180,
                        ),
                        disableAnimation: widget.isStreaming,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ],
      );
    } else {
      // Grid layout for 3+ images
      return Row(
        key: ValueKey('user_grid_${attachmentIds.join('_')}'),
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Flexible(
            child: Container(
              constraints: const BoxConstraints(maxWidth: 280),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: Spacing.xs,
                runSpacing: Spacing.xs,
                children: attachmentIds.map<Widget>((attachmentId) {
                  return Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(AppBorderRadius.md),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(AppBorderRadius.md),
                      child: EnhancedAttachment(
                        key: ValueKey('user_grid_attachment_$attachmentId'),
                        attachmentId: attachmentId,
                        isUserMessage: true,
                        constraints: BoxConstraints(
                          maxWidth: imageCount == 3 ? 135 : 90,
                          maxHeight: imageCount == 3 ? 135 : 90,
                        ),
                        disableAnimation: widget.isStreaming,
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
          ),
        ],
      );
    }
  }

  Widget _buildUserNonImageFiles(List<dynamic> nonImageFiles) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Flexible(
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: nonImageFiles.map<Widget>((file) {
              final fileUrl = file['url'] as String?;

              if (fileUrl == null) return const SizedBox.shrink();

              // Extract file ID from URL - handle both formats:
              // /api/v1/files/{id} and /api/v1/files/{id}/content
              String attachmentId = fileUrl;
              if (fileUrl.contains('/api/v1/files/')) {
                final fileIdMatch = _fileIdPattern.firstMatch(fileUrl);
                if (fileIdMatch != null) {
                  attachmentId = fileIdMatch.group(1)!;
                }
              }

              return EnhancedAttachment(
                key: ValueKey('user_file_attachment_$attachmentId'),
                attachmentId: attachmentId,
                file: file,
                isMarkdownFormat: false,
                isUserMessage: true,
                constraints: const BoxConstraints(maxWidth: 280, maxHeight: 80),
                disableAnimation: widget.isStreaming,
              );
            }).toList(),
          ),
        ),
      ],
    );
  }

  Widget _buildUserNoteFiles(List<dynamic> noteFiles) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Flexible(
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: noteFiles.map<Widget>(_buildNoteAttachmentCard).toList(),
          ),
        ),
      ],
    );
  }

  Widget _buildLibraryAttachments(List<LibraryAttachment> items) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Flexible(
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: items
                .map<Widget>(_buildLibraryAttachmentChip)
                .toList(growable: false),
          ),
        ),
      ],
    );
  }

  /// A library item's name, with no action: opening it is not offered.
  Widget _buildLibraryAttachmentChip(LibraryAttachment item) {
    final theme = context.conduitTheme;
    final ios = Platform.isIOS;
    final icon = switch (item.kind) {
      LibraryAttachmentKind.canvas =>
        ios ? CupertinoIcons.scribble : Icons.draw_outlined,
      LibraryAttachmentKind.artifact =>
        ios ? CupertinoIcons.cube : Icons.view_in_ar_outlined,
      LibraryAttachmentKind.chat =>
        ios ? CupertinoIcons.chat_bubble : Icons.chat_bubble_outline,
      LibraryAttachmentKind.collection =>
        ios ? CupertinoIcons.folder : Icons.folder_outlined,
    };
    return Semantics(
      container: true,
      label: item.name,
      child: ExcludeSemantics(
        child: Container(
          constraints: const BoxConstraints(maxWidth: 280),
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.sm,
          ),
          decoration: BoxDecoration(
            color: theme.cardBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.md),
            border: Border.all(
              color: theme.textPrimary.withValues(alpha: 0.12),
              width: BorderWidth.regular,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, color: theme.accentText, size: IconSize.medium),
              const SizedBox(width: Spacing.sm),
              Flexible(
                child: Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.labelStyle.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHermesLocalReferenceFiles(List<dynamic> files) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        Flexible(
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: Spacing.xs,
            runSpacing: Spacing.xs,
            children: files
                .map<Widget>(_buildHermesLocalReferenceCard)
                .toList(growable: false),
          ),
        ),
      ],
    );
  }

  Widget _buildHermesLocalReferenceCard(dynamic file) {
    final theme = context.conduitTheme;
    final rawName = file is Map
        ? (file['name'] ?? file['filename'])?.toString().trim() ?? ''
        : '';
    final filename = rawName.isEmpty
        ? AppLocalizations.of(context)!.file
        : rawName;
    final rawSize = file is Map ? file['size'] : null;
    final size = rawSize is num ? rawSize.toInt() : int.tryParse('$rawSize');
    final sizeLabel = size == null
        ? ''
        : LocaleDisplayFormatters.bytes(context, size);
    final extension = FileTypeUtils.extensionFromName(filename);
    final id = file is Map
        ? (file['id'] ?? file['libreChatFileId'])?.toString() ?? ''
        : '';

    return Semantics(
      container: true,
      label: [
        filename,
        if (!isImageFile(file)) AppLocalizations.of(context)!.document,
        if (sizeLabel.isNotEmpty) sizeLabel,
      ].join(', '),
      child: ExcludeSemantics(
        child: Container(
          key: id.isEmpty
              ? ObjectKey(file)
              : ValueKey('hermes-local-file-$id'),
          constraints: const BoxConstraints(maxWidth: 280),
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.sm,
            vertical: Spacing.sm,
          ),
          decoration: BoxDecoration(
            color: theme.cardBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.md),
            border: Border.all(
              color: theme.textPrimary.withValues(alpha: 0.12),
              width: BorderWidth.regular,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: theme.buttonPrimary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppBorderRadius.small),
                ),
                alignment: Alignment.center,
                child: Icon(
                  FileTypeUtils.iconForExtension(extension),
                  color: theme.accentTextOnTint,
                  size: IconSize.medium,
                ),
              ),
              const SizedBox(width: Spacing.sm),
              Flexible(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      filename,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.labelStyle.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    if (sizeLabel.isNotEmpty)
                      Text(
                        sizeLabel,
                        style: AppTypography.labelMediumStyle.copyWith(
                          color: theme.textSecondary.withValues(alpha: 0.7),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNoteAttachmentCard(dynamic file) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final noteId = file is Map ? file['id']?.toString() : null;
    final rawTitle = file is Map
        ? (file['name'] ?? file['title'])?.toString().trim() ?? ''
        : '';
    final title = rawTitle.isEmpty ? l10n.untitled : rawTitle;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 280),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: noteId == null || noteId.isEmpty
            ? null
            : () {
                ConduitHaptics.selectionClick();
                openNoteFromChat(noteId);
              },
        child: Container(
          padding: const EdgeInsets.all(Spacing.md),
          decoration: BoxDecoration(
            color: theme.cardBackground,
            borderRadius: BorderRadius.circular(AppBorderRadius.md),
            border: Border.all(
              color: theme.textPrimary.withValues(alpha: 0.12),
              width: BorderWidth.regular,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: theme.buttonPrimary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppBorderRadius.small),
                ),
                alignment: Alignment.center,
                child: Icon(
                  Platform.isIOS
                      ? CupertinoIcons.doc_text
                      : Icons.sticky_note_2_outlined,
                  color: theme.accentTextOnTint,
                  size: IconSize.medium,
                ),
              ),
              const SizedBox(width: Spacing.sm),
              Flexible(
                child: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Map<String, String>? _headersForFile(dynamic file) {
    if (file is! Map) return null;
    final rawHeaders = file['headers'];
    if (rawHeaders is! Map) return null;
    final result = <String, String>{};
    rawHeaders.forEach((key, value) {
      final keyString = key?.toString();
      final valueString = value?.toString();
      if (keyString != null &&
          keyString.isNotEmpty &&
          valueString != null &&
          valueString.isNotEmpty) {
        result[keyString] = valueString;
      }
    });
    return result.isEmpty ? null : result;
  }

  // Assistant-only helpers removed; this widget renders only user bubbles.

  @override
  void dispose() {
    _editController.dispose();
    _editFocusNode.dispose();
    super.dispose();
  }

  List<ConduitContextMenuAction> _buildMessageActions(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return [
      for (final action in userMessageActions(
        editing: _isEditing,
        readOnly: widget.readOnly,
        allowsEdit: widget.allowsEdit,
        deletable: widget.onDelete != null,
        serverWritten: widget.message.serverWritten != null,
      ))
        switch (action) {
          UserMessageAction.edit => ConduitContextMenuAction(
            cupertinoIcon: CupertinoIcons.pencil,
            sfSymbol: 'pencil',
            materialIcon: Icons.edit_outlined,
            label: l10n.edit,
            onBeforeClose: () => ConduitHaptics.selectionClick(),
            takeKeyboard: _focusEditor,
            inPlace: true,
            onSelected: () async {
              if (mounted) _startInlineEdit();
            },
          ),
          UserMessageAction.delete => ConduitContextMenuAction(
            cupertinoIcon: CupertinoIcons.delete,
            sfSymbol: 'trash',
            materialIcon: Icons.delete_outline,
            label: l10n.delete,
            destructive: true,
            onBeforeClose: () => ConduitHaptics.mediumImpact(),
            onSelected: () async {
              widget.onDelete?.call();
            },
          ),
          UserMessageAction.copy => ConduitContextMenuAction(
            cupertinoIcon: CupertinoIcons.square_on_square,
            sfSymbol: 'square.on.square',
            materialIcon: Icons.content_copy,
            label: l10n.copy,
            onBeforeClose: () => ConduitHaptics.selectionClick(),
            onSelected: () async {
              if (widget.onCopy != null) {
                widget.onCopy!();
              }
            },
          ),
        },
    ];
  }

  @override
  Widget build(BuildContext context) => switch (widget.message) {
    final ChatMessage message => ContextCompactionLine.above(
      message,
      _buildUserMessage(),
    ),
    _ => _buildUserMessage(),
  };

  /// Who wrote this question, where it was not this account: in a chat shared
  /// with Allow replies, on either side.
  String? _otherAuthor() {
    final message = widget.message;
    if (message is! ChatMessage) return null;
    return ref.watch(
      currentUserProvider2.select(
        (user) => message.otherAuthorName(user?.id, user?.name ?? user?.username),
      ),
    );
  }

  Widget _buildUserMessage() {
    final theme = context.conduitTheme;
    final hasImages =
        widget.message.attachmentIds != null &&
        widget.message.attachmentIds!.isNotEmpty;
    final hasText = widget.message.content.isNotEmpty;
    final filePartitions = _currentFilePartitions();
    final hasFilesFromArray = filePartitions?.hasRenderableFiles ?? false;
    // Prefer input/textPrimary colors during inline editing to avoid low contrast
    final inlineEditTextColor = theme.textPrimary;
    final inlineEditFill = theme.surfaceContainer.withValues(alpha: 0.92);
    final bubbleMaxWidth = math.min(
      MediaQuery.sizeOf(context).width * 0.78,
      640.0,
    );
    // Tail-less, borderless fill: the neutral tone alone separates the turn.
    const bubbleBorderRadius = BorderRadius.all(
      Radius.circular(AppBorderRadius.chatBubble),
    );
    final actions = _buildMessageActions(context);
    final uploads = hasFilesFromArray
        ? _buildUserFileImages(filePartitions!)
        : hasImages
        ? _buildUserAttachmentImages()
        : null;
    // Library items are beside the uploads, never instead of them: they
    // take no part in choosing between the files and the attachment ids.
    final libraryFiles = filePartitions?.libraryFiles ?? const [];
    final attachmentContent = libraryFiles.isEmpty
        ? uploads
        : Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              ?uploads,
              if (uploads != null) const SizedBox(height: Spacing.xs),
              _buildLibraryAttachments(libraryFiles),
            ],
          );

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: Spacing.lg, left: Spacing.xxl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (_otherAuthor() case final author?)
            Padding(
              padding: const EdgeInsets.only(
                bottom: Spacing.xs,
                left: Spacing.sm,
                right: Spacing.sm,
              ),
              child: Text(
                author,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.labelSmallStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
            ),
          // Display images outside and above the text bubble (iMessage style)
          // Prioritize files array over attachmentIds to avoid duplication
          if (attachmentContent != null)
            ConduitContextMenu(
              key: ValueKey(widget.message.id),
              actions: actions,
              useNativeMenu: true,
              child: attachmentContent,
            ),

          // Display text bubble if there's text content
          if (hasText) const SizedBox(height: Spacing.xs),
          if (hasText)
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: bubbleMaxWidth),
                    child: ConduitContextMenu(
                      key: ValueKey(widget.message.id),
                      actions: actions,
                      useNativeMenu: true,
                      child: Container(
                        key: const Key('user-message-bubble-surface'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: Spacing.md,
                          vertical: Spacing.sm + Spacing.xxs,
                        ),
                        decoration: BoxDecoration(
                          color: theme.chatBubbleUser,
                          borderRadius: bubbleBorderRadius,
                        ),
                        child: _isEditing
                            ? DecoratedBox(
                                decoration: BoxDecoration(
                                  color: inlineEditFill,
                                  borderRadius: BorderRadius.circular(
                                    AppBorderRadius.small,
                                  ),
                                  border: Border.all(
                                    color: theme.inputBorderFocused
                                        .withValues(alpha: 0.5),
                                    width: BorderWidth.thin,
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: Spacing.xs,
                                    vertical: Spacing.xxs,
                                  ),
                                  child: TypedTextDirection(
                                    controller: _editController,
                                    child: AdaptiveTextField(
                                      controller: _editController,
                                      focusNode: _editFocusNode,
                                      maxLines: null,
                                      style: AppTypography.chatMessageStyle
                                          .copyWith(
                                            color: inlineEditTextColor,
                                          ),
                                      onSubmitted: (_) => _saveInlineEdit(),
                                      padding: EdgeInsets.zero,
                                      cupertinoDecoration:
                                          const BoxDecoration(),
                                      decoration: context.conduitInputStyles
                                          .borderless()
                                          .copyWith(
                                            isCollapsed: true,
                                            contentPadding: EdgeInsets.zero,
                                          ),
                                    ),
                                  ),
                                ),
                              )
                            : ChatSendFlightTarget(
                                messageId: widget.message.id?.toString() ?? '',
                                child: DirectedPlainText(
                                  shownQuestionText(widget.message.content),
                                  style: AppTypography.chatMessageStyle
                                      .copyWith(
                                        color: theme.chatBubbleUserText,
                                      ),
                                ),
                              ),
                      ),
                    ),
                  ),
                ),
              ],
            ),

          // Edit action buttons - show Save/Cancel when editing
          if (_isEditing) ...[
            const SizedBox(height: Spacing.sm),
            _buildEditActionButtons(),
          ] else if (_heldByServer) ...[
            const SizedBox(height: Spacing.xs),
            _buildHeldCaption(),
          ],
        ],
      ),
    );
  }

  /// Whether the server holds this message until a reply still running in
  /// the chat ends (Open WebUI 0.13.4): it answers the message then.
  bool get _heldByServer {
    final message = widget.message;
    return message is ChatMessage && message.isHeldByServer;
  }

  Widget _buildHeldCaption() {
    final theme = context.conduitTheme;
    return Row(
      key: const Key('user-message-held-caption'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          Platform.isIOS ? CupertinoIcons.clock : Icons.schedule,
          size: IconSize.xs,
          color: theme.textSecondary,
        ),
        const SizedBox(width: Spacing.xs),
        Flexible(
          child: Text(
            AppLocalizations.of(context)!.chatHeldMessageWaiting,
            style: AppTypography.small.copyWith(color: theme.textSecondary),
          ),
        ),
      ],
    );
  }

  Widget _buildEditActionButtons() {
    ref.listen(activeConversationProvider, (_, _) => _showHeldEdit());
    final held = ref.watch(unsentEditProvider(_messageId));
    final onItsWay = held != null && held.refusal == null;
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;

    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        // Cancel button
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _cancelInlineEdit,
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.md,
              vertical: Spacing.xs,
            ),
            decoration: BoxDecoration(
              color: theme.surfaceContainer,
              borderRadius: BorderRadius.circular(AppBorderRadius.small),
              border: Border.all(
                color: theme.cardBorder,
                width: BorderWidth.thin,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Platform.isIOS ? CupertinoIcons.xmark : Icons.close,
                  size: IconSize.xs,
                  color: theme.textSecondary,
                ),
                const SizedBox(width: Spacing.xs),
                Text(
                  l10n.cancel,
                  style: AppTypography.standard.copyWith(
                    color: theme.textSecondary,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: Spacing.sm),
        // Save button
        Opacity(
          opacity: onItsWay ? Alpha.disabled : 1,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onItsWay ? null : _saveInlineEdit,
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.md,
                vertical: Spacing.xs,
              ),
              decoration: BoxDecoration(
                color: theme.buttonPrimary,
                borderRadius: BorderRadius.circular(AppBorderRadius.small),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Platform.isIOS ? CupertinoIcons.check_mark : Icons.check,
                    size: IconSize.xs,
                    color: theme.buttonPrimaryText,
                  ),
                  const SizedBox(width: Spacing.xs),
                  Text(
                    ref.watch(
                          chatMessagesProvider.select(
                            (all) => isUnansweredQuestion(all, _messageId),
                          ),
                        )
                        ? l10n.send
                        : l10n.save,
                    style: AppTypography.standard.copyWith(
                      color: theme.buttonPrimaryText,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  // Assistant-only message renderer removed.

  void _startInlineEdit() {
    if (_isEditing) return;
    // Once shown, an edit is the message itself, and this editor another one's.
    final held = ref.read(unsentEditProvider(_messageId));
    _shown = held == null || held.shown ? null : held.edit;
    _openEditor(
      (held?.refusal == null ? _shown?.words : null) ??
          _typedLast ??
          _shown?.words ??
          widget.message.content ??
          '',
      focus: false,
    );
  }

  void _cancelInlineEdit() {
    if (!_isEditing) return;
    ref.read(unsentEditsProvider.notifier).cancel(_messageId);
    if (_keptIn case final box?) {
      ref.read(openEditsProvider.notifier).forget(box, _messageId);
    }
    setState(() {
      _shown = null;
      _isEditing = false;
      _editController.text = widget.message.content ?? '';
    });
    _editFocusNode.unfocus();
  }

  Future<void> _saveInlineEdit() async {
    final held = ref.read(unsentEditProvider(_messageId));
    if (held != null && held.refusal == null) return;
    final newText = _editController.text.trim();
    final oldText = (widget.message.content ?? '').toString();
    if (newText.isEmpty ||
        newText == oldText &&
            !isUnansweredQuestion(ref.read(chatMessagesProvider), _messageId)) {
      _cancelInlineEdit();
      return;
    }

    // Resending drops this message from the transcript, which disposes this
    // bubble while the send is still running. A WidgetRef read after that
    // fails; the ownership helpers turn the failure into "no database", so the
    // send skipped its outbox drain and the reply waited for the next
    // five-minute sync. The scope's container outlives the bubble.
    final container = ProviderScope.containerOf(context, listen: false);
    final messageId = _messageId;
    if (messageId.isEmpty) return;
    final edits = container.read(unsentEditsProvider.notifier);
    final begun = edits.begin(messageId, newText);
    if (begun == null) return;
    var edit = begun;
    _shown = edit;
    final onAskedAgain = widget.onAskedAgain;
    final typed = container.read(openEditsProvider.notifier);
    final box = container.read(composerDraftContextProvider);
    typed.saving(box, messageId, newText);

    try {
      // Core re-sends the edit: Hermes replays it, anything else truncates
      // after the message and sends the new text as a new turn.
      final asked = await runAskingForEarlierMessages(
        context,
        container,
        (agreed) async {
          final taken = await resendEditedUserMessage(
            container,
            agreed: agreed,
            messageId: messageId,
            newText: newText,
            isCancelled: () => edit.cancelled,
            onTaken: () {
              typed.taken(box, messageId);
              edits.done(edit);
            },
            onShown: (question, answer) {
              edits.show(edit);
              onAskedAgain?.call(question, answer);
            },
          );
          if (!taken) {
            throw ChatSendNotSent('Not sent: its message is not here.');
          }
        },
      );
      if (!asked) {
        typed.refused(box, messageId);
        edits.refuse(edit, _SaidNo.instance);
      }
    } on ChatEditCancelledException {
      // Cancelled before anything was sent.
      typed.taken(box, messageId);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'inline-edit-failed',
        scope: 'chat/edit',
        error: error,
        stackTrace: stackTrace,
        data: {'messageId': messageId},
      );
      typed.refused(box, messageId);
      edits.refuse(edit, error);
    }
  }
}
