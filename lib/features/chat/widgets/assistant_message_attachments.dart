part of 'assistant_message_widget.dart';

extension _AssistantMessageAttachments on _AssistantMessageWidgetState {
  String _processContentForImages(String content) =>
      markStandaloneBase64Images(content);

  Widget _buildAttachmentItems() {
    if (widget.message.attachmentIds == null ||
        widget.message.attachmentIds!.isEmpty) {
      return const SizedBox.shrink();
    }

    final imageCount = widget.message.attachmentIds!.length;

    // Preserve stable attachments when another item arrives. Crossfading the
    // whole grid made already-loaded images disappear and re-enter.
    if (imageCount == 1) {
      return Container(
        key: ValueKey('single_item_${widget.message.attachmentIds![0]}'),
        child: EnhancedAttachment(
          attachmentId: widget.message.attachmentIds![0],
          isMarkdownFormat: true,
          constraints: const BoxConstraints(maxWidth: 500, maxHeight: 400),
          disableAnimation: _uiTreatsAsStreaming,
        ),
      );
    }

    return Wrap(
      key: const ValueKey('assistant-attachment-grid'),
      spacing: Spacing.sm,
      runSpacing: Spacing.sm,
      children: widget.message.attachmentIds!.map<Widget>((attachmentId) {
        return EnhancedAttachment(
          key: ValueKey('attachment_$attachmentId'),
          attachmentId: attachmentId,
          isMarkdownFormat: true,
          constraints: BoxConstraints(
            maxWidth: imageCount == 2 ? 245 : 160,
            maxHeight: imageCount == 2 ? 245 : 160,
          ),
          disableAnimation: _uiTreatsAsStreaming,
        );
      }).toList(),
    );
  }
}
