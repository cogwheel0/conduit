import '../../../services/file_refusal.dart';
import '../../../utils/debug_logger.dart';
import '../models/direct_completion.dart';
import '../models/direct_connection_profile.dart';
import 'direct_chat_input.dart';
import 'direct_provider_adapter.dart';

const int kMaxOpenRouterImagePromptCharacters = 32 * 1024;
const int kMaxOpenRouterImageApiResponseBytes = 32 * 1024 * 1024;
const int _kMaxBase64Characters = ((20 * 1024 * 1024 + 2) ~/ 3) * 4;
const int _kMaxResults = 10;

/// How long the model list is waited for before a message goes without it.
const _listWait = Duration(seconds: 10);

/// The model that makes pictures on OpenRouter: the one [chosen] in Settings,
/// or its default.
String openRouterImageModel(String? chosen) => switch (chosen?.trim()) {
  null || '' => 'openai/gpt-5-image',
  final model => model,
};

/// An adapter that knows how many pictures an OpenRouter model makes one from.
abstract interface class OpenRouterImageInputs {
  /// Null when OpenRouter's list does not say.
  Future<int?> openRouterInputImageLimit(
    DirectConnectionProfile profile,
    String imageModel,
  );
}

/// The most pictures [imageModel] takes by [catalog], OpenRouter's list of
/// image models (`GET /images/models`): none when it lists no
/// `input_references` for it, null when it does not list the model.
int? openRouterImageLimitIn(Object? catalog, String imageModel) {
  final models = catalog is Map ? catalog['data'] : null;
  if (models is! List) return null;
  for (final model in models) {
    if (model is! Map || model['id'] != imageModel) continue;
    final parameters = model['supported_parameters'];
    if (parameters is! Map) return null;
    return switch (parameters['input_references']) {
      null => 0,
      {'max': final num most} => most.toInt(),
      _ => null,
    };
  }
  return null;
}

DirectChatMessage? _question(List<DirectChatMessage> messages) => messages
    .where((message) => message.role.trim().toLowerCase() == 'user')
    .lastOrNull;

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

/// Refuses the question [messages] end with when OpenRouter's image route would
/// go without some of its files: before anything of it is sent, or paid for.
/// With the model's limit not known, its pictures go, and OpenRouter answers.
Future<void> ensureOpenRouterImageRouteTakes({
  required DirectProviderAdapter adapter,
  required DirectConnectionProfile profile,
  required String? imageModel,
  required List<DirectChatMessage> messages,
}) async {
  final question = _question(messages);
  if (question == null) return;
  for (final part in question.parts) {
    if (part is! DirectFilePart) continue;
    throw DirectFileRefusedException(
      FileRefusal(
        FileRefusalReason.fileUnsupported,
        name: directShownFileName(part.filename),
      ),
    );
  }
  // Its documents go as text, behind its words.
  final characters = question.parts.whereType<DirectTextPart>().fold(
    0,
    (sum, part) => sum + part.text.length,
  );
  if (question.attachments.isNotEmpty &&
      characters > kMaxOpenRouterImagePromptCharacters) {
    throw const DirectFileRefusedException(
      FileRefusal(FileRefusalReason.tooMuchText),
    );
  }
  final pictures = openRouterInputReferences(messages).length;
  if (pictures == 0) return;
  int? limit;
  try {
    limit = adapter is OpenRouterImageInputs
        ? await (adapter as OpenRouterImageInputs)
              .openRouterInputImageLimit(
                profile,
                openRouterImageModel(imageModel),
              )
              .timeout(_listWait)
        : null;
  } catch (error) {
    DebugLogger.warning(
      'image-models-failed',
      scope: 'direct-connections/openrouter/image',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
  if (limit == null || pictures <= limit) return;
  throw DirectFileRefusedException(
    limit == 0
        ? const FileRefusal(FileRefusalReason.imageModelTakesNoImages)
        : FileRefusal(FileRefusalReason.tooManyImages, limit: limit),
  );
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
