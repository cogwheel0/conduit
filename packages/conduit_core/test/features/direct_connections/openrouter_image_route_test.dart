import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/answer_failure.dart' show AnswerErrorCode;
import 'package:conduit_core/services/file_refusal.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// OpenRouter: its list of image models is [models], null when it can't be
/// read. Every request is kept.
final class _OpenRouter implements HttpClientAdapter {
  _OpenRouter(this.models);

  final List<Map<String, dynamic>>? models;

  /// What it refuses a request for a picture with.
  int? refuses;
  final requests = <RequestOptions>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final path = options.uri.path;
    if (path.endsWith('/images/models') && models == null) {
      return ResponseBody.fromString('{}', 503);
    }
    if (refuses case final status? when path.endsWith('/images')) {
      return ResponseBody.fromString(
        jsonEncode({
          'error': {'message': 'No such brush'},
        }),
        status,
        headers: {
          'content-type': ['application/json'],
        },
      );
    }
    return ResponseBody.fromString(
      jsonEncode(
        path.endsWith('/images/models')
            ? {'data': models}
            : path.endsWith('/images')
            ? {
                'data': [
                  {'b64_json': 'AQID', 'media_type': 'image/png'},
                ],
              }
            : {
                'choices': [
                  {
                    'message': {'role': 'assistant', 'content': 'Refined'},
                  },
                ],
              },
      ),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }
}

void main() {
  const picture = 'data:image/png;base64,AAAA';
  final profile = DirectConnectionProfile(
    id: 'router',
    name: 'OpenRouter',
    adapterKey: kOpenAiCompatibleAdapterKey,
    baseUrl: kOpenRouterApiBaseUrl,
    apiKey: 'synthetic',
  );
  (OpenAiCompatibleAdapter, _OpenRouter) open([
    List<Map<String, dynamic>>? models = const [],
  ]) {
    final http = _OpenRouter(models);
    return (
      OpenAiCompatibleAdapter(
        dioFactory: (_) => Dio()..httpClientAdapter = http,
        closeClients: false,
      ),
      http,
    );
  }

  DirectChatMessage question({
    int pictures = 0,
    String text = 'Make it snow',
    DirectFilePart? file,
  }) => DirectChatMessage(
    role: 'user',
    parts: [
      DirectTextPart(text),
      for (var i = 0; i < pictures; i++) const DirectImagePart(picture),
      ?file,
    ],
  );

  Map<String, dynamic> model(String id, {int? takes}) => {
    'id': id,
    'supported_parameters': {
      if (takes != null)
        'input_references': {'type': 'range', 'min': 0, 'max': takes},
    },
  };

  test('the pictures of the question go to the image model, with its words as '
      'they are, and no earlier picture', () async {
    final (adapter, http) = open();
    await adapter
        .startCompletion(
          profile,
          DirectCompletionRequest(
            remoteModelId: 'kettle-model',
            enableImageGeneration: true,
            imageGenerationModel: 'studio/brush',
            messages: [
              DirectChatMessage(
                role: 'user',
                parts: const [
                  DirectTextPart('What is this?'),
                  DirectImagePart('data:image/png;base64,BBBB'),
                ],
              ),
              DirectChatMessage.text(role: 'assistant', text: 'A pond.'),
              question(pictures: 2),
            ],
          ),
        )
        .events
        .drain<void>();
    final sent = http.requests.first;
    check(sent.uri.path).equals('/api/v1/images');
    check(sent.data as Map)
      ..['prompt'].equals('Make it snow')
      ..['input_references'].isA<List>().deepEquals([
        for (var i = 0; i < 2; i++)
          {
            'type': 'image_url',
            'image_url': {'url': picture},
          },
      ]);
  });

  test('what the image model cannot take is refused', () {
    FileRefusal? refusal({
      String words = 'Make it snow',
      int pictures = 0,
      String? pdf,
      String documents = '',
      int? limit,
    }) => openRouterImageRouteRefusal(
      words: words,
      pictures: pictures,
      pdf: pdf,
      prompt: '$words$documents',
      limit: limit,
    );
    const most = kMaxOpenRouterImagePromptCharacters;

    check(refusal()).isNull();
    check(refusal(limit: 0)).isNull();
    check(refusal(pictures: 1, limit: 1)).isNull();
    // OpenRouter says of one it does not list.
    check(refusal(pictures: 9)).isNull();
    check(refusal(pictures: 2, limit: 1))
        .equals(const FileRefusal(FileRefusalReason.tooManyImages, limit: 1));
    check(refusal(pictures: 1, limit: 0))
        .equals(const FileRefusal(FileRefusalReason.imageModelTakesNoImages));
    // It takes no more, whatever a model lists.
    for (final limit in [null, 20]) {
      check(refusal(pictures: 16, limit: limit)).isNull();
      check(
        refusal(pictures: 17, limit: limit),
      ).equals(const FileRefusal(FileRefusalReason.tooManyImages, limit: 16));
    }
    check(refusal(pdf: 'plan.pdf')).equals(
      const FileRefusal(FileRefusalReason.fileUnsupported, name: 'plan.pdf'),
    );
    check(refusal(documents: 'x' * most))
        .equals(const FileRefusal(FileRefusalReason.tooMuchText));
    // Words alone are written anew to fit; with a picture they go as they are.
    for (final (over, pictures, reason) in [
      (1, 0, null),
      (0, 1, null),
      (1, 1, FileRefusalReason.tooMuchText),
    ]) {
      check(refusal(words: 'x' * (most + over), pictures: pictures)?.reason)
          .equals(reason);
    }
    // A document's text is not the user's words.
    check(refusal(words: ' ', pictures: 1, documents: 'A plan.'))
        .equals(const FileRefusal(FileRefusalReason.pictureNeedsWords));
  });

  test('the list of image models is asked for once and kept', () async {
    Future<(OpenRouterImageLists, _OpenRouter)> asked(
      List<Map<String, dynamic>>? models,
    ) async {
      final (adapter, http) = open(models);
      final container = ProviderContainer(
        overrides: [
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([adapter]),
          ),
        ],
      );
      addTearDown(container.dispose);
      final lists = container.read(openRouterImageListsProvider);
      for (var i = 0; i < 2; i++) {
        lists
          ..ask(profile)
          ..ask(profile);
        await pumpEventQueue();
      }
      return (lists, http);
    }

    final (lists, http) = await asked([
      model('studio/brush', takes: 1),
      model('studio/pen'),
      {'id': 'studio/odd'},
    ]);
    check(http.requests).length.equals(1);
    check([
      for (final id in ['brush', 'pen', 'odd', 'new'])
        lists.limitOf(profile, 'studio/$id'),
    ]).deepEquals([1, 0, null, null]);

    // Another address of the connection has a list of its own.
    final moved = DirectConnectionProfile(
      id: profile.id,
      name: profile.name,
      adapterKey: profile.adapterKey,
      baseUrl: 'https://eu.openrouter.ai/api/v1',
      apiKey: 'synthetic',
    );
    check(lists.limitOf(moved, 'studio/pen')).isNull();
    lists.ask(moved);
    await pumpEventQueue();
    check(http.requests).length.equals(2);
    check(lists.limitOf(moved, 'studio/pen')).equals(0);

    // One that can't be read, or is none, is asked for again.
    for (final none in [
      <String, dynamic>{},
      {'data': 'soon'},
      null,
    ]) {
      check(() => openRouterImageLimitsIn(none)).throws<FormatException>();
    }
    final (unread, failing) = await asked(null);
    check(failing.requests).length.equals(2);
    check(unread.limitOf(profile, 'studio/pen')).isNull();
  });

  test('a picture without words is not sent with older words', () async {
    final (adapter, http) = open();
    await adapter
        .startCompletion(
          profile,
          DirectCompletionRequest(
            remoteModelId: 'kettle-model',
            enableImageGeneration: true,
            imageGenerationModel: 'studio/brush',
            messages: [
              question(text: 'A pond at noon'),
              DirectChatMessage.text(role: 'assistant', text: 'Here it is.'),
              question(pictures: 1, text: ''),
            ],
          ),
        )
        .events
        .drain<void>();
    check(http.requests).isEmpty();
  });

  // The setting to change is the image model's, not the chat's.
  for (final (status, code) in [
    (404, AnswerErrorCode.imageModelUnavailable),
    (400, AnswerErrorCode.refused),
  ]) {
    test(
      'a $status to a request for a picture is told as ${code.name}',
      () async {
        final (adapter, http) = open();
        http.refuses = status;
        final events = await adapter
            .startCompletion(
              profile,
              DirectCompletionRequest(
                remoteModelId: 'kettle-model',
                enableImageGeneration: true,
                imageGenerationModel: 'studio/gone',
                messages: [question()],
              ),
            )
            .events
            .toList();
        check(events.whereType<DirectStreamError>().single.failure).isNotNull()
          ..has((it) => it.code, 'code').equals(code)
          ..has((it) => it.words, 'words').equals('No such brush');
      },
    );
  }
}
