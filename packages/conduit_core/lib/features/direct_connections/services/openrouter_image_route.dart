import '../../../models/answer_failure.dart' show AnswerErrorCode;
import '../../../services/file_refusal.dart';
import '../models/direct_completion.dart';
import '../models/direct_connection_profile.dart';

const int kMaxOpenRouterImagePromptCharacters = 32 * 1024;

/// The most pictures `POST /images` takes, whatever a model lists.
const int kMaxOpenRouterInputReferences = 16;
const int kMaxOpenRouterImageApiResponseBytes = 32 * 1024 * 1024;
const int _kMaxBase64Characters = ((20 * 1024 * 1024 + 2) ~/ 3) * 4;
const int _kMaxResults = 10;

/// The model that makes pictures on OpenRouter: the one [chosen] in Settings,
/// or its default.
String openRouterImageModel(String? chosen) => switch (chosen?.trim()) {
  null || '' => 'openai/gpt-5.4-image-2',
  final model => model,
};

/// An adapter that can read OpenRouter's list of image models.
abstract interface class OpenRouterImageInputs {
  /// [openRouterImageLimitsIn] of the list.
  Future<Map<String, int>> openRouterImageLimits(
    DirectConnectionProfile profile,
  );
}

/// How many pictures each model of [catalog], OpenRouter's list of image
/// models (`GET /images/models`), makes one from: none when it lists no
/// `input_references` for it. One whose limit it does not say is left out.
/// Throws for an answer that is no such list.
Map<String, int> openRouterImageLimitsIn(Object? catalog) {
  final models = catalog is Map ? catalog['data'] : null;
  if (models is! List) throw const FormatException('No list of image models.');
  return {
    for (final model in models)
      if (model case {
        'id': final String id,
        'supported_parameters': final Map<Object?, Object?> parameters,
      })
        id: ?switch (parameters['input_references']) {
          null => 0,
          {'max': final num most} => most.toInt(),
          _ => null,
        },
  };
}

/// OpenRouter's 404 to the Image API, read as [error]: it has not the model it
/// was asked for, which is the one in Settings and not the chat's.
DirectProviderException openRouterImageModelMissing(
  DirectProviderException error,
) => DirectProviderException(
  error.message,
  statusCode: error.statusCode,
  cause: error.cause,
  failure: DirectFailure(
    AnswerErrorCode.imageModelUnavailable,
    words: error.failure?.words,
  ),
);

DirectChatMessage? _question(List<DirectChatMessage> messages) => messages
    .where((message) => message.role.trim().toLowerCase() == 'user')
    .lastOrNull;

/// The words of the question [messages] end with; null when it has none.
String? openRouterQuestionWords(List<DirectChatMessage> messages) =>
    _wordsOf(_question(messages));

/// The latest words the user wrote in [messages].
String? openRouterLatestWords(List<DirectChatMessage> messages) => messages
    .reversed
    .where((message) => message.role.trim().toLowerCase() == 'user')
    .map(_wordsOf)
    .nonNulls
    .firstOrNull;

String? _wordsOf(DirectChatMessage? message) {
  final text = (message?.parts ?? const <DirectContentPart>[])
      .whereType<DirectTextPart>()
      .map((part) => part.text.trim())
      .where((part) => part.isNotEmpty)
      .join('\n');
  if (text.isEmpty) return null;
  return text.length <= kMaxOpenRouterImagePromptCharacters
      ? text
      : text.substring(0, kMaxOpenRouterImagePromptCharacters);
}

/// The pictures of the question [messages] end with, as the Image API takes
/// them.
List<Map<String, dynamic>> openRouterInputReferences(
  List<DirectChatMessage> messages,
) => [
  for (final part in _question(messages)?.parts ?? const <DirectContentPart>[])
    if (part is DirectImagePart)
      {
        'type': 'image_url',
        'image_url': {'url': part.url},
      },
];

/// Why a question can't go to OpenRouter's image route as it is; null when it
/// can. [words] are the user's own, [prompt] those with the text of the
/// documents behind them, [pictures] how many are attached, [pdf] the name of
/// a PDF among the files. Words alone are shortened to fit, as they are written
/// anew; what comes with files is not. With the model's [limit] not known, its
/// pictures go, and OpenRouter answers.
FileRefusal? openRouterImageRouteRefusal({
  required String words,
  required int pictures,
  required String? pdf,
  required String prompt,
  required int? limit,
}) {
  if (pdf != null) {
    return FileRefusal(
      FileRefusalReason.fileUnsupported,
      name: pdf.isEmpty ? null : pdf,
    );
  }
  if ((pictures > 0 || prompt != words) &&
      prompt.trim().length > kMaxOpenRouterImagePromptCharacters) {
    return const FileRefusal(FileRefusalReason.tooMuchText);
  }
  if (pictures == 0) return null;
  if (words.trim().isEmpty) {
    return const FileRefusal(FileRefusalReason.pictureNeedsWords);
  }
  if (limit == 0) {
    return const FileRefusal(FileRefusalReason.imageModelTakesNoImages);
  }
  final most = limit == null || limit > kMaxOpenRouterInputReferences
      ? kMaxOpenRouterInputReferences
      : limit;
  return pictures > most
      ? FileRefusal(FileRefusalReason.tooManyImages, limit: most)
      : null;
}

/// The pictures in the Image API's [value].
List<({String dataUrl, String mediaType})> openRouterImageApiResults(
  Object? value,
) {
  if (value is! Iterable) return const [];
  final images = <({String dataUrl, String mediaType})>[];
  for (final rawImage in value) {
    if (images.length >= _kMaxResults) break;
    if (rawImage is! Map) continue;
    final rawBase64 = rawImage['b64_json'];
    if (rawBase64 is! String || rawBase64.isEmpty) continue;
    final mediaType = _normalizedMediaType(rawImage['media_type']);
    if (mediaType == null ||
        rawBase64.length > _kMaxBase64Characters ||
        !_isValidBase64(rawBase64)) {
      continue;
    }
    images.add((
      dataUrl: 'data:$mediaType;base64,$rawBase64',
      mediaType: mediaType,
    ));
  }
  return List.unmodifiable(images);
}

String? _normalizedMediaType(Object? value) {
  final mediaType = value?.toString().trim().toLowerCase();
  if (mediaType == null || mediaType.isEmpty) return 'image/png';
  if (!mediaType.startsWith('image/') ||
      mediaType.length > 128 ||
      mediaType.contains(RegExp(r'[\r\n\u0000]'))) {
    return null;
  }
  return mediaType;
}

bool _isValidBase64(String value) {
  if (value.isEmpty || value.length % 4 != 0) return false;
  var paddingStarted = false;
  var padding = 0;
  for (var index = 0; index < value.length; index++) {
    final code = value.codeUnitAt(index);
    final isAlphabet =
        (code >= 0x41 && code <= 0x5a) ||
        (code >= 0x61 && code <= 0x7a) ||
        (code >= 0x30 && code <= 0x39) ||
        code == 0x2b ||
        code == 0x2f;
    if (isAlphabet && !paddingStarted) continue;
    if (code == 0x3d && index >= value.length - 2) {
      paddingStarted = true;
      padding++;
      if (padding <= 2) continue;
    }
    return false;
  }
  return !paddingStarted || value.length % 4 == 0;
}
