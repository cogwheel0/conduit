import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

/// OpenRouter: its list of image models is [models], null when it can't be
/// read, and never comes when [hangs]. Every request is kept.
final class _OpenRouter implements HttpClientAdapter {
  _OpenRouter(this.models, {this.hangs = false});

  final bool hangs;
  var listCancelled = false;

  final List<Map<String, dynamic>>? models;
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
    if (hangs && path.endsWith('/images/models')) {
      await cancelFuture;
      listCancelled = true;
      return ResponseBody.fromString('{}', 200);
    }
    if (path.endsWith('/images/models') && models == null) {
      return ResponseBody.fromString('{}', 503);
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
    bool hangs = false,
  ]) {
    final http = _OpenRouter(models, hangs: hangs);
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

  test('what the image model cannot take is refused before the send', () async {
    final models = [model('studio/brush', takes: 1), model('studio/pen')];
    Future<FileRefusal?> refused(
      DirectChatMessage question,
      String imageModel, {
      List<Map<String, dynamic>>? listed,
      bool hasDocuments = false,
    }) async {
      final (adapter, http) = open(listed ?? models);
      try {
        await ensureOpenRouterImageRouteTakes(
          adapter: adapter,
          profile: profile,
          imageModel: imageModel,
          messages: [question],
          hasDocuments: hasDocuments,
        );
      } on DirectFileRefusedException catch (error) {
        return error.refusal;
      } finally {
        check(http.requests.every((request) => request.method == 'GET'))
            .isTrue();
      }
      return null;
    }

    check(await refused(question(pictures: 1), 'studio/brush')).isNull();
    check(await refused(question(), 'studio/pen')).isNull();
    // One it does not list may take them: OpenRouter says.
    check(await refused(question(pictures: 9), 'studio/new')).isNull();
    // Not made from an older question's words.
    check(await refused(question(pictures: 1, text: ' '), 'studio/brush'))
        .equals(const FileRefusal(FileRefusalReason.pictureNeedsWords));
    check(await refused(question(pictures: 2), 'studio/brush'))
        .equals(const FileRefusal(FileRefusalReason.tooManyImages, limit: 1));
    check(await refused(question(pictures: 1), 'studio/pen'))
        .equals(const FileRefusal(FileRefusalReason.imageModelTakesNoImages));
    check(
      await refused(
        question(
          file: const DirectFilePart(
            filename: 'plan.pdf',
            dataUrl: 'data:application/pdf;base64,AAAA',
          ),
        ),
        'studio/brush',
      ),
    ).equals(
      const FileRefusal(FileRefusalReason.fileUnsupported, name: 'plan.pdf'),
    );
    final long = 'x' * (kMaxOpenRouterImagePromptCharacters + 1);
    check(await refused(question(text: long), 'studio/pen', hasDocuments: true))
        .equals(const FileRefusal(FileRefusalReason.tooMuchText));
    // Long words of the user's own are not a file's.
    check(await refused(question(text: long, pictures: 1), 'studio/brush'))
        .isNull();
    // OpenRouter takes no more, whatever a model lists.
    check(
      await refused(
        question(pictures: 17),
        'studio/wall',
        listed: [model('studio/wall', takes: 20)],
      ),
    ).equals(const FileRefusal(FileRefusalReason.tooManyImages, limit: 16));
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

  for (final (what, stops) in [
    ('after ten seconds', false),
    ('with a Stop', true),
  ]) {
    test('a model list that never comes is given up $what', () {
      fakeAsync((time) {
        final (adapter, http) = open(null, true);
        final stop = Completer<void>();
        var over = false;
        ensureOpenRouterImageRouteTakes(
          adapter: adapter,
          profile: profile,
          imageModel: 'studio/pen',
          messages: [question(pictures: 1)],
          hasDocuments: false,
          stopped: stop.future,
        ).then((_) => over = true);
        time.elapse(const Duration(seconds: 9));
        check((over, http.listCancelled)).equals((false, false));
        stops ? stop.complete() : time.elapse(const Duration(seconds: 1));
        time.flushMicrotasks();
        time.elapse(Duration.zero);
        check((over, http.listCancelled)).equals((true, true));
      });
    });
  }

  test('a model list that cannot be read holds nothing back', () async {
    final (adapter, _) = open(null);
    await ensureOpenRouterImageRouteTakes(
      adapter: adapter,
      profile: profile,
      imageModel: 'studio/pen',
      messages: [question(pictures: 1)],
      hasDocuments: false,
    );
  });
}
