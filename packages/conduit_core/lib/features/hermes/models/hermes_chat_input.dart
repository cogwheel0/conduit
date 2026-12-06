import 'dart:convert';

import 'package:openai_dart/openai_dart.dart' as openai;

/// The largest file or image one message carries to a Desktop Gateway:
/// Hermes Desktop's cap on an attachment for a remote gateway
/// (`WEBAPP_ATTACHMENT_MAX_BYTES`).
const int kHermesMaxAttachmentBytes = 16 * 1024 * 1024;

/// Images in one message to a Desktop Gateway: the gateway's count for a
/// prompt's attachments (`session_ingress_media._ATTACHMENT_LIMIT`).
const int kHermesMaxInlineImages = 10;

/// Image bytes in one message to a Desktop Gateway. Hermes Desktop sets no
/// total of its own: each image is held to [kHermesMaxAttachmentBytes].
const int kHermesMaxDecodedImageBytes =
    kHermesMaxInlineImages * kHermesMaxAttachmentBytes;

/// Images in one message to the API server, and their bytes together: the
/// server refuses a request body over 10,000,000 bytes
/// (`api_server.MAX_REQUEST_BYTES`), and images go in it as base64 (6 MB
/// is 8 MB there, leaving room for the words and the history).
const int kHermesApiServerMaxImages = 4;
const int kHermesApiServerMaxImageBytes = 6 * 1024 * 1024;

/// What a replay of earlier messages carries to the API server, and what a
/// message rebuilt to be sent again (Regenerate) may carry: the API
/// server's per-message limits.
const int kHermesMaxReplayImages = kHermesApiServerMaxImages;
const int kHermesMaxReplayDecodedImageBytes = kHermesApiServerMaxImageBytes;
const int kHermesMaxReplayDocuments = 4;

const String kHermesApiServerTooManyImagesMessage =
    'Hermes supports up to 4 images per message.';
const String kHermesApiServerImagesTooLargeMessage =
    'Hermes images must be 6 MB or less in total.';

const String kHermesImageTooLargeMessage =
    'Hermes takes images of up to '
    '${kHermesMaxAttachmentBytes ~/ (1024 * 1024)} MB.';
const String kHermesTooManyImagesMessage =
    'Hermes takes up to $kHermesMaxInlineImages images in a message.';
const String kHermesLocalDocumentIdPrefix = 'hermes-local:';

final class HermesChatInputException implements Exception {
  const HermesChatInputException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Typed input for Hermes's multimodal HTTP endpoints.
///
/// Text-only turns deliberately serialize as the legacy scalar string. Turns
/// containing images or files serialize as the OpenAI Responses-style content
/// list accepted by Hermes's OpenAI-compatible Responses endpoint.
sealed class HermesChatInput {
  const HermesChatInput();

  factory HermesChatInput.text(String text) = HermesTextChatInput;

  factory HermesChatInput.multimodal(Iterable<HermesChatContentPart> parts) =
      HermesMultimodalChatInput;

  Object toJson();

  /// The SDK-owned Responses input used at the HTTP protocol boundary.
  openai.ResponseInput toResponseInput();

  /// Responses accepts a scalar string for text-only turns, but multimodal
  /// content parts must be nested inside an input message.
  Object toResponsesJson() => toResponseInput().toJson();
}

final class HermesTextChatInput extends HermesChatInput {
  HermesTextChatInput(this.text) {
    if (text.trim().isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be empty');
    }
  }

  final String text;

  @override
  String toJson() => text;

  @override
  openai.ResponseInput toResponseInput() => openai.ResponseInput.text(text);
}

final class HermesMultimodalChatInput extends HermesChatInput {
  HermesMultimodalChatInput(Iterable<HermesChatContentPart> parts)
    : parts = List.unmodifiable(parts) {
    if (this.parts.isEmpty) {
      throw ArgumentError.value(parts, 'parts', 'must not be empty');
    }
  }

  final List<HermesChatContentPart> parts;

  @override
  List<Map<String, dynamic>> toJson() => [
    for (final part in parts) part.toJson(),
  ];

  @override
  openai.ResponseInput toResponseInput() => openai.ResponseInput.items([
    openai.MessageItem.user([
      for (final part in parts) part.toResponseContent(),
    ]),
  ]);
}

sealed class HermesChatContentPart {
  const HermesChatContentPart();

  Map<String, dynamic> toJson();

  openai.InputContent toResponseContent();
}

final class HermesInputTextPart extends HermesChatContentPart {
  HermesInputTextPart(this.text) {
    if (text.trim().isEmpty) {
      throw ArgumentError.value(text, 'text', 'must not be empty');
    }
  }

  final String text;

  @override
  Map<String, dynamic> toJson() => toResponseContent().toJson();

  @override
  openai.InputContent toResponseContent() => openai.InputContent.text(text);
}

/// An image data URL or remote HTTP(S) URL accepted by Hermes.
final class HermesInputImagePart extends HermesChatContentPart {
  HermesInputImagePart(String imageUrl, {String? detail})
    : imageUrl = imageUrl.trim(),
      detail = detail?.trim() {
    // Only inspect the short scheme prefix. Lowercasing a multi-megabyte data
    // URL would briefly duplicate the entire encoded image in memory.
    final prefixLength = this.imageUrl.length < 16 ? this.imageUrl.length : 16;
    final normalizedPrefix = this.imageUrl
        .substring(0, prefixLength)
        .toLowerCase();
    final isImageDataUrl =
        normalizedPrefix.startsWith('data:image/') &&
        this.imageUrl.contains(',');
    final isRemoteUrl =
        normalizedPrefix.startsWith('https://') ||
        normalizedPrefix.startsWith('http://');
    if (!isImageDataUrl && !isRemoteUrl) {
      throw ArgumentError.value(
        this.imageUrl,
        'imageUrl',
        'must be an HTTP(S) URL or data:image/... URL',
      );
    }
    if (this.detail != null && this.detail!.isEmpty) {
      throw ArgumentError.value(this.detail, 'detail', 'must not be empty');
    }
    if (this.detail != null) {
      try {
        openai.ImageDetail.fromJson(this.detail!);
      } on FormatException {
        throw ArgumentError.value(
          this.detail,
          'detail',
          'must be auto, low, high, or original',
        );
      }
    }
  }

  final String imageUrl;
  final String? detail;

  @override
  Map<String, dynamic> toJson() => toResponseContent().toJson();

  @override
  openai.InputContent toResponseContent() => openai.InputContent.imageUrl(
    imageUrl,
    detail: detail == null ? null : openai.ImageDetail.fromJson(detail!),
  );
}

/// Ephemeral local file bytes used by Responses and Desktop Gateway requests.
/// Conduit never persists this data URL in chat metadata.
final class HermesInputFilePart extends HermesChatContentPart {
  HermesInputFilePart({
    required this.filename,
    required this.mediaType,
    required this.base64Data,
  }) {
    if (filename.trim().isEmpty || filename.length > 512) {
      throw ArgumentError.value(filename, 'filename', 'must be a safe name');
    }
    if (mediaType.length > 128 ||
        !RegExp(r'^[a-z0-9][a-z0-9!#$&^_.+-]*/[a-z0-9][a-z0-9!#$&^_.+-]*$')
            .hasMatch(mediaType)) {
      throw ArgumentError.value(mediaType, 'mediaType', 'must be a MIME type');
    }
    if (base64Data.isEmpty) {
      throw ArgumentError.value(base64Data, 'base64Data', 'must not be empty');
    }
    try {
      base64Decode(base64Data);
    } on FormatException {
      throw ArgumentError.value(base64Data, 'base64Data', 'must be Base64');
    }
  }

  final String filename;
  final String mediaType;
  final String base64Data;

  bool get isPdf => mediaType == 'application/pdf';
  String get dataUrl => 'data:$mediaType;base64,$base64Data';

  @override
  Map<String, dynamic> toJson() => toResponseContent().toJson();

  @override
  openai.InputContent toResponseContent() => openai.InputContent.fileData(
    base64Data,
    mediaType: mediaType,
    filename: filename,
  );
}
