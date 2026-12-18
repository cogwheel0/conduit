import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:ollama_dart/ollama_dart.dart' as ollama;
import 'package:uuid/uuid.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/services/direct_stream_progress.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/models/ollama_keep_alive.dart';
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_http_client.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/direct_reasoning_tags.dart';
import 'package:conduit_core/features/direct_connections/services/ollama_cloud_tools.dart';
import 'package:conduit_core/features/direct_connections/services/ollama_stream_parser.dart';

final class OllamaAdapter
    implements
        DirectProviderAdapter,
        CancellableDirectModelDiscovery,
        DirectModelLifecycleAdapter {
  static const int _maxShowConcurrency = 4;

  OllamaAdapter({
    DirectDioFactory? dioFactory,
    DirectHttpClientPool? clientPool,
    this.closeClients = true,
    this.streamFirstEventTimeout = kDirectStreamFirstEventTimeout,
    this.streamIdleTimeout = kDirectStreamIdleTimeout,
    this.streamMaxDuration = kDirectStreamMaxDuration,
    this.maxStreamBytes = kMaxDirectStreamBytes,
    this.maxStreamCharacters = kMaxDirectStreamCharacters,
    this.maxStreamEvents = kMaxDirectStreamEvents,
    this.successDrainTimeout = kDirectSuccessDrainTimeout,
    this.maxSuccessDrainBytes = kMaxDirectSuccessDrainBytes,
    this.toolApprovalTimeout = kDirectToolApprovalTimeout,
    this.contextWindowFor,
  }) : _dioFactory = dioFactory,
       _clientPool = clientPool ?? DirectHttpClientPool(),
       _ownsClientPool = clientPool == null {
    validateDirectCompletionStreamLimits(
      firstEventTimeout: streamFirstEventTimeout,
      idleTimeout: streamIdleTimeout,
      maxDuration: streamMaxDuration,
      maxBytes: maxStreamBytes,
      maxCharacters: maxStreamCharacters,
      maxEvents: maxStreamEvents,
    );
    if (successDrainTimeout <= Duration.zero) {
      throw ArgumentError.value(successDrainTimeout, 'successDrainTimeout');
    }
    if (maxSuccessDrainBytes <= 0) {
      throw RangeError.value(maxSuccessDrainBytes, 'maxSuccessDrainBytes');
    }
    if (toolApprovalTimeout <= Duration.zero) {
      throw ArgumentError.value(toolApprovalTimeout, 'toolApprovalTimeout');
    }
  }

  final DirectDioFactory? _dioFactory;
  final DirectHttpClientPool _clientPool;
  final bool _ownsClientPool;
  final bool closeClients;
  final Duration streamFirstEventTimeout;
  final Duration streamIdleTimeout;
  final Duration streamMaxDuration;
  final int maxStreamBytes;
  final int maxStreamCharacters;
  final int maxStreamEvents;
  final Duration successDrainTimeout;
  final int maxSuccessDrainBytes;
  final Duration toolApprovalTimeout;

  /// The context limit the user set for a Direct model id, or null.
  ///
  /// A local Ollama server gets it as `num_ctx` on every request for that
  /// model (chat, history summary, load and unload). Ollama reloads a model
  /// whenever a request asks for a different window, so the requests must
  /// agree. Without a limit nothing is sent and the server's own default
  /// stays in charge, because a larger window costs memory.
  final int? Function(String directModelId)? contextWindowFor;

  int? _contextWindow(DirectConnectionProfile profile, String remoteModelId) {
    if (!profile.supportsOllamaModelLifecycle) return null;
    final value = contextWindowFor?.call(
      DirectModelId.encode(profile.id, remoteModelId),
    );
    return value != null && value > 0 ? value : null;
  }

  /// [options] with `num_ctx` set to [contextWindow] when there is one.
  static Map<String, dynamic>? _withContextWindow(
    Object? options,
    int? contextWindow,
  ) {
    final merged = <String, dynamic>{
      if (options is Map)
        for (final entry in options.entries) entry.key.toString(): entry.value,
      'num_ctx': ?contextWindow,
    };
    return merged.isEmpty ? null : merged;
  }

  @override
  String get key => kOllamaAdapterKey;

  ({Dio dio, void Function() release}) _client(
    DirectConnectionProfile profile,
  ) {
    final factory = _dioFactory;
    if (factory != null) {
      final dio = factory(profile);
      const DirectHttpClientFactory().configure(dio, profile);
      return (
        dio: dio,
        release: () {
          if (closeClients) dio.close(force: true);
        },
      );
    }
    final lease = _clientPool.acquire(profile);
    return (dio: lease.dio, release: lease.release);
  }

  void dispose() {
    if (_ownsClientPool) _clientPool.dispose();
  }

  @override
  Future<List<DirectRemoteModel>> listModels(DirectConnectionProfile profile) =>
      _listModels(profile);

  @override
  Future<List<DirectRemoteModel>> listModelsCancellable(
    DirectConnectionProfile profile, {
    required DirectDiscoveryCancellation cancellation,
  }) => _listModels(profile, cancellation: cancellation);

  Future<List<DirectRemoteModel>> _listModels(
    DirectConnectionProfile profile, {
    DirectDiscoveryCancellation? cancellation,
  }) async {
    cancellation?.throwIfCancelled();
    final manualModels = directManualModels(profile);
    if (manualModels != null) {
      if (!profile.isOllamaCloud) return manualModels;
      return [
        for (final model in manualModels)
          DirectRemoteModel(
            id: model.id,
            name: model.name,
            description: model.description,
            isMultimodal: model.isMultimodal,
            capabilities: const {'ollama_cloud': true, 'web_search': true},
          ),
      ];
    }

    final client = _client(profile);
    final dio = client.dio;
    final requestCancellation = cancellation == null ? null : CancelToken();
    if (cancellation != null) {
      unawaited(
        cancellation.whenCancelled.then<void>((_) {
          if (!requestCancellation!.isCancelled) {
            requestCancellation.cancel('model discovery superseded');
          }
        }),
      );
    }
    try {
      final response = await dio.get<ResponseBody>(
        'api/tags',
        cancelToken: requestCancellation,
        options: Options(responseType: ResponseType.stream),
      );
      cancellation?.throwIfCancelled();
      final responseBody = response.data;
      if (responseBody == null) {
        throw const FormatException('Ollama model list response is empty.');
      }
      final body = await decodeDirectJsonBody(responseBody);
      final rawModels = body['models'];
      if (rawModels is! List) {
        throw const FormatException('Ollama model list is missing.');
      }
      final candidates = <_OllamaModelCandidate>[];
      final seen = <String>{};
      for (final item in rawModels.whereType<Map>()) {
        final map = item.cast<String, dynamic>();
        final model = _decodeModelSummary(map);
        final id = (model.name ?? model.model)?.trim();
        if (id == null || id.isEmpty || !seen.add(id)) continue;
        final details = map['details'];
        final families = _lowercaseStringList(model.details?.families);
        final capabilities = details is Map
            ? _lowercaseStringList(details['capabilities'])
            : const <String>[];
        candidates.add(
          _OllamaModelCandidate(
            id: id,
            details: details is Map ? details : null,
            families: families,
            capabilities: capabilities,
            size: model.size ?? map['size'],
            modifiedAt: model.modifiedAt ?? map['modified_at'],
          ),
        );
      }
      cancellation?.throwIfCancelled();
      return await _enrichModels(
        dio,
        profile,
        candidates,
        cancellation: cancellation,
        requestCancellation: requestCancellation,
      );
    } on DirectDiscoveryCancelled {
      rethrow;
    } catch (error) {
      cancellation?.throwIfCancelled();
      final normalized = normalizeDirectProviderError(error);
      final safeMessage = sanitizeDirectProviderErrorMessage(
        normalized.message,
        sensitiveValues: directProfileSensitiveValues(profile),
      );
      DebugLogger.error(
        'models-failed',
        scope: 'direct-connections/ollama',
        error: safeMessage,
      );
      throw normalized;
    } finally {
      client.release();
    }
  }

  @override
  Future<Set<String>> listRunningModelIds(
    DirectConnectionProfile profile,
  ) async {
    _requireModelLifecycle(profile);
    final client = _client(profile);
    try {
      final response = await client.dio.get<ResponseBody>(
        'api/ps',
        options: Options(responseType: ResponseType.stream),
      );
      final responseBody = response.data;
      if (responseBody == null) {
        throw const FormatException('Ollama running model response is empty.');
      }
      final body = await decodeDirectJsonBody(responseBody);
      final running = ollama.PsResponse.fromJson(body).models;
      if (running == null) {
        throw const FormatException('Ollama running model list is missing.');
      }
      return Set.unmodifiable({
        for (final model in running)
          if ((model.model ?? model.name)?.trim() case final id?
              when id.isNotEmpty)
            id,
      });
    } catch (error) {
      final normalized = normalizeDirectProviderError(error);
      throw DirectProviderException(
        sanitizeDirectProviderErrorMessage(
          normalized.message,
          sensitiveValues: directProfileSensitiveValues(profile),
        ),
        statusCode: normalized.statusCode,
      );
    } finally {
      client.release();
    }
  }

  @override
  Future<void> loadModel(
    DirectConnectionProfile profile,
    String remoteModelId, {
    String? keepAlive,
  }) => _setModelLoaded(profile, remoteModelId, keepAlive: keepAlive);

  @override
  Future<void> unloadModel(
    DirectConnectionProfile profile,
    String remoteModelId,
  ) => _setModelLoaded(profile, remoteModelId, keepAlive: '0');

  Future<void> _setModelLoaded(
    DirectConnectionProfile profile,
    String remoteModelId, {
    String? keepAlive,
  }) async {
    _requireModelLifecycle(profile);
    final modelId = remoteModelId.trim();
    if (modelId.isEmpty) {
      throw const DirectProviderException('Ollama model id is missing.');
    }
    final normalizedKeepAlive = keepAlive == null
        ? null
        : normalizeOllamaKeepAlive(keepAlive);
    final client = _client(profile);
    try {
      final request = ollama.ChatRequest(
        model: modelId,
        messages: const [],
        stream: false,
        keepAlive: normalizedKeepAlive == null
            ? null
            : ollama.KeepAlive.fromJson(
                ollamaKeepAliveApiValue(normalizedKeepAlive),
              ),
      );
      final options = _withContextWindow(
        null,
        _contextWindow(profile, modelId),
      );
      final response = await client.dio.post<ResponseBody>(
        'api/chat',
        data: <String, dynamic>{...request.toJson(), 'options': ?options},
        options: Options(responseType: ResponseType.stream),
      );
      final responseBody = response.data;
      if (responseBody == null) {
        throw const FormatException('Ollama lifecycle response is empty.');
      }
      final body = await decodeDirectJsonBody(responseBody);
      if (body['error'] != null) {
        throw DirectProviderException(directErrorMessage(body['error']));
      }
      if (body['done'] != true) {
        throw const FormatException('Ollama lifecycle response is invalid.');
      }
    } catch (error) {
      final normalized = normalizeDirectProviderError(error);
      throw DirectProviderException(
        sanitizeDirectProviderErrorMessage(
          normalized.message,
          sensitiveValues: directProfileSensitiveValues(profile),
        ),
        statusCode: normalized.statusCode,
      );
    } finally {
      client.release();
    }
  }

  void _requireModelLifecycle(DirectConnectionProfile profile) {
    if (!profile.supportsOllamaModelLifecycle) {
      throw const DirectProviderException(
        'Model memory controls are unavailable for Ollama Cloud.',
      );
    }
  }

  Future<List<DirectRemoteModel>> _enrichModels(
    Dio dio,
    DirectConnectionProfile profile,
    List<_OllamaModelCandidate> candidates, {
    DirectDiscoveryCancellation? cancellation,
    CancelToken? requestCancellation,
  }) async {
    final models = List<DirectRemoteModel?>.filled(candidates.length, null);
    var nextIndex = 0;

    Future<void> worker() async {
      while (true) {
        cancellation?.throwIfCancelled();
        if (nextIndex >= candidates.length) return;
        final index = nextIndex++;
        models[index] = await _enrichModel(
          dio,
          profile,
          candidates[index],
          cancellation: cancellation,
          requestCancellation: requestCancellation,
        );
        cancellation?.throwIfCancelled();
      }
    }

    // `/api/show` can be noticeably slow for larger catalogs. A small worker
    // pool overlaps independent probes without flooding a local Ollama server;
    // indexed writes retain the first-seen order from `/api/tags`.
    final workerCount = candidates.length < _maxShowConcurrency
        ? candidates.length
        : _maxShowConcurrency;
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
    return List.generate(candidates.length, (index) => models[index]!);
  }

  Future<DirectRemoteModel> _enrichModel(
    Dio dio,
    DirectConnectionProfile profile,
    _OllamaModelCandidate candidate, {
    DirectDiscoveryCancellation? cancellation,
    CancelToken? requestCancellation,
  }) async {
    // `api/tags` does not reliably expose modalities. Each deduplicated model
    // is enriched once per discovery pass via Ollama's `api/show`. Avoid a
    // cross-refresh cache so model replacement, auth/header edits, and older
    // servers cannot leave stale capability authority behind.
    cancellation?.throwIfCancelled();
    final shown = await _fetchShowDetails(
      dio,
      profile,
      candidate.id,
      cancellation: cancellation,
      requestCancellation: requestCancellation,
    );
    cancellation?.throwIfCancelled();
    final effectiveCapabilities = shown == null
        ? candidate.capabilities
        : <String>{
            ...candidate.capabilities,
            ...shown.capabilities,
          }.toList(growable: false);
    return DirectRemoteModel(
      id: candidate.id,
      name: candidate.id,
      isMultimodal:
          candidate.families.contains('clip') ||
          effectiveCapabilities.contains('vision') ||
          (shown?.advertisesVision ?? false),
      capabilities: {
        if (profile.isOllamaCloud) ...{
          'ollama_cloud': true,
          'web_search': true,
        },
        if (effectiveCapabilities.contains('tools')) 'tool_calling': true,
        if (effectiveCapabilities.contains('thinking')) 'thinking': true,
        if (candidate.details != null) 'details': candidate.details!,
        if (effectiveCapabilities.isNotEmpty)
          'capabilities': effectiveCapabilities,
        if (candidate.size != null) 'size': candidate.size,
        if (candidate.modifiedAt != null) 'modified_at': candidate.modifiedAt,
      },
    );
  }

  Future<_OllamaShowDetails?> _fetchShowDetails(
    Dio dio,
    DirectConnectionProfile profile,
    String modelId, {
    DirectDiscoveryCancellation? cancellation,
    CancelToken? requestCancellation,
  }) async {
    try {
      cancellation?.throwIfCancelled();
      final response = await dio.post<ResponseBody>(
        'api/show',
        cancelToken: requestCancellation,
        data: ollama.ShowRequest(model: modelId).toJson(),
        options: Options(responseType: ResponseType.stream),
      );
      final responseBody = response.data;
      if (responseBody == null) return null;
      final body = await decodeDirectJsonBody(responseBody);
      cancellation?.throwIfCancelled();
      final shown = ollama.ShowResponse.fromJson(body);
      final capabilities = _lowercaseStringList(shown.capabilities);
      return _OllamaShowDetails(
        capabilities: capabilities,
        advertisesVision:
            capabilities.contains('vision') ||
            _hasVisionMetadata(shown, body['projector_info']),
      );
    } on DirectDiscoveryCancelled {
      rethrow;
    } catch (_) {
      cancellation?.throwIfCancelled();
      // A single old/broken model must not hide the entire catalog. Retain the
      // conservative /api/tags heuristic and retry on the next refresh.
      DebugLogger.warning(
        'model-capabilities-unavailable',
        scope: 'direct-connections/ollama',
        // Model ids come from the remote catalog and are deliberately omitted
        // from logs: a hostile peer can put credentials or control text there.
      );
      return null;
    }
  }

  @override
  Future<DirectConnectionProbe> probe(DirectConnectionProfile profile) async {
    if (profile.manualModelIds.isNotEmpty) {
      return _probeManualConnection(profile);
    }
    try {
      final models = await listModels(profile);
      return DirectConnectionProbe(reachable: true, modelCount: models.length);
    } on DirectProviderException catch (error) {
      return DirectConnectionProbe(reachable: false, message: error.message);
    }
  }

  Future<DirectConnectionProbe> _probeManualConnection(
    DirectConnectionProfile profile,
  ) async {
    final client = _client(profile);
    final dio = client.dio;
    try {
      // Ollama Cloud documents `/api/tags` as its non-generative liveness
      // endpoint. Self-hosted servers retain the cheaper `/api/version` probe.
      final response = await dio.get<ResponseBody>(
        profile.isOllamaCloud ? 'api/tags' : 'api/version',
        options: Options(responseType: ResponseType.stream),
      );
      final responseBody = response.data;
      if (responseBody == null) {
        throw const FormatException('Ollama probe response is empty.');
      }
      final body = await decodeDirectJsonBody(responseBody);
      if (profile.isOllamaCloud) {
        if (body['models'] is! List) {
          throw const FormatException('Ollama model list is missing.');
        }
      } else {
        final version = ollama.VersionResponse.fromJson(body).version?.trim();
        if (version == null || version.isEmpty) {
          throw const FormatException('Ollama version response is invalid.');
        }
      }
      return DirectConnectionProbe(
        reachable: true,
        modelCount: profile.manualModelIds.length,
      );
    } catch (error) {
      final normalized = normalizeDirectProviderError(error);
      return DirectConnectionProbe(
        reachable: false,
        message: normalized.message,
      );
    } finally {
      client.release();
    }
  }

  @override
  DirectCompletionRun startCompletion(
    DirectConnectionProfile profile,
    DirectCompletionRequest request,
  ) {
    final client = _client(profile);
    final dio = client.dio;
    final requestOptions = _withContextWindow(
      request.parameters['options'],
      _contextWindow(profile, request.remoteModelId),
    );
    final cancelToken = CancelToken();
    final transportCancelToken = CancelToken();
    final controller = StreamController<DirectStreamEvent>();
    final settled = Completer<void>();
    final sensitiveValues = directProfileSensitiveValues(profile);
    var successfulProtocolTerminal = false;
    unawaited(
      cancelToken.whenCancel.then<void>((error) {
        if (!successfulProtocolTerminal && !transportCancelToken.isCancelled) {
          transportCancelToken.cancel(error.error ?? 'run cancelled');
        }
      }),
    );
    controller.onCancel = () {
      if (!successfulProtocolTerminal && !cancelToken.isCancelled) {
        cancelToken.cancel('listener cancelled');
      }
    };

    unawaited(
      Future<void>(() async {
        var terminalSent = false;
        var answerEvents = 0;
        void emit(DirectStreamEvent event) {
          if (directEventStartsAnswer(event)) answerEvents++;
          controller.add(event);
        }

        void emitDone() {
          if (!terminalSent && !controller.isClosed) {
            successfulProtocolTerminal = true;
            terminalSent = true;
            emit(const DirectStreamDone());
          }
        }

        void emitSafeError(String message, {int? statusCode}) {
          if (!terminalSent && !controller.isClosed) {
            terminalSent = true;
            emit(DirectStreamError(message, statusCode: statusCode));
          }
        }

        void emitProtocolError(Object? payload, {int? statusCode}) {
          emitSafeError(
            directErrorMessage(payload, sensitiveValues: sensitiveValues),
            statusCode: statusCode,
          );
        }

        var transportCompletedCleanly = false;
        try {
          rejectUnsupportedDirectToolParameters(request.parameters);
          final budget = DirectStreamBudget(
            maxCharacters: maxStreamCharacters,
            maxEvents: maxStreamEvents,
          );
          var hasCompletion = false;
          final messages = requireSerializableDirectMessages(request.messages);
          if (request.enableImageGeneration ||
              messages.any(
                (message) =>
                    message.parts.any((part) => part is DirectFilePart),
              )) {
            throw const DirectProviderException(
              'This Ollama connection does not support that Direct capability.',
            );
          }
          final webToolsEnabled =
              request.enableWebSearch && profile.supportsOllamaCloudWebSearch;
          final localTools = request.tools;
          final localToolsEnabled = localTools != null;
          if (request.enableWebSearch && !webToolsEnabled) {
            throw const DirectProviderException(
              'Ollama web search requires an Ollama Cloud connection.',
            );
          }
          final keepAlive = profile.supportsOllamaModelLifecycle
              ? profile.ollamaKeepAliveFor(request.remoteModelId)
              : null;
          final thinking = profile.ollamaThinkingFor(request.remoteModelId);
          final conversation = <Map<String, dynamic>>[
            for (final message in messages) _ollamaMessage(message).toJson(),
          ];
          final webToolSession = OllamaCloudToolSession();
          final guard = DirectToolLoopGuard();

          rounds:
          for (var round = 0; ; round++) {
            final finalAnswer = guard.mustAnswer;
            final roundContent = StringBuffer();
            final roundThinking = StringBuffer();
            final roundToolCalls = <_OllamaToolCall>[];
            ollama.ChatStreamEvent? terminalEvent;
            final sdkRequest = ollama.ChatRequest(
              model: request.remoteModelId,
              messages: const [],
              stream: true,
              keepAlive: keepAlive == null
                  ? null
                  : ollama.KeepAlive.fromJson(
                      ollamaKeepAliveApiValue(keepAlive),
                    ),
            );
            final response = await dio.post<ResponseBody>(
              'api/chat',
              cancelToken: transportCancelToken,
              data: {
                ...request.parameters,
                ...sdkRequest.toJson(),
                'options': ?requestOptions,
                'messages': conversation,
                if (thinking != null) 'think': thinking.apiValue,
                // Ollama has no tool_choice, so the final request, which must
                // be answered without tools, leaves them out.
                if ((webToolsEnabled || localToolsEnabled) && !finalAnswer)
                  'tools': <Map<String, dynamic>>[
                    if (webToolsEnabled) ...kOllamaCloudWebToolDefinitions,
                    if (localTools != null)
                      for (final definition in localTools.definitions)
                        definition.toFunctionJson(),
                  ],
              },
              options: Options(
                responseType: ResponseType.stream,
                receiveTimeout: streamFirstEventTimeout,
                headers: const {'Accept': 'application/x-ndjson'},
              ),
            );
            final body = response.data;
            if (body == null) {
              throw const FormatException('Ollama returned an empty body.');
            }
            final answersBefore = answerEvents;
            await for (final payload in parseOllamaNdjson(
              directStreamingResponseBytes(
                body,
                firstEventTimeout: streamFirstEventTimeout,
                answering: () => answerEvents > answersBefore,
                idleTimeout: streamIdleTimeout,
                maxDuration: streamMaxDuration,
                maxBytes: maxStreamBytes,
                successfulProtocolTerminal: () => successfulProtocolTerminal,
                successDrainTimeout: successDrainTimeout,
                maxSuccessDrainBytes: maxSuccessDrainBytes,
              ),
            )) {
              if (controller.isClosed) break;
              if (terminalSent) {
                if (successfulProtocolTerminal) continue;
                break;
              }
              budget.addEvent();
              if (payload['error'] != null) {
                emitProtocolError(payload['error']);
                break;
              }
              final progress = directStreamProgress(payload);
              if (progress != null) {
                controller.add(progress);
                if (payload['message'] == null && payload['done'] != true) {
                  continue;
                }
              }
              final rawMessage = payload['message'];
              if (rawMessage is Map) {
                final unsolicitedToolCalls = rawMessage['tool_calls'];
                if (!webToolsEnabled &&
                    !localToolsEnabled &&
                    ((unsolicitedToolCalls is Iterable &&
                            unsolicitedToolCalls.isNotEmpty) ||
                        (unsolicitedToolCalls is Map &&
                            unsolicitedToolCalls.isNotEmpty))) {
                  throw const DirectProviderException(
                    kDirectToolCallingUnsupportedMessage,
                  );
                }
              }
              final event = _decodeChatStreamEvent(payload);
              final message = event.message;
              if (message != null) {
                // `thinking` is Ollama's native field. Retain the older
                // `reasoning_content` alias for compatible proxies.
                final reasoning =
                    message.thinking ??
                    (rawMessage is Map
                        ? rawMessage['reasoning_content']?.toString()
                        : null);
                if (reasoning != null && reasoning.isNotEmpty) {
                  budget.add(reasoning);
                  roundThinking.write(reasoning);
                  hasCompletion = hasCompletion || reasoning.trim().isNotEmpty;
                  emit(DirectReasoningDelta(reasoning));
                }
                final content = message.content;
                if (content != null && content.isNotEmpty) {
                  budget.add(content);
                  roundContent.write(content);
                  hasCompletion = hasCompletion || content.trim().isNotEmpty;
                  emit(DirectContentDelta(content));
                }
                if (rawMessage is Map) {
                  roundToolCalls.addAll(
                    _decodeOllamaToolCalls(
                      rawMessage['tool_calls'],
                      round: round,
                      startingIndex: roundToolCalls.length,
                    ),
                  );
                  // Rounds are unbounded, so one response must not run an
                  // unbounded batch. The OpenAI adapters apply the same cap.
                  if (roundToolCalls.length > kDirectMaxToolCalls) {
                    throw const DirectProviderException(
                      'The provider requested too many tool calls in one '
                      'response.',
                    );
                  }
                }
              }
              if (event.done == true) terminalEvent = event;
            }
            if (terminalSent || controller.isClosed) break;
            if (terminalEvent == null) {
              throw const DirectProviderException(
                'The Ollama stream ended before its done marker.',
              );
            }
            if (finalAnswer &&
                roundToolCalls.isNotEmpty &&
                roundContent.toString().trim().isEmpty) {
              throw const DirectProviderException(
                kDirectToolLoopNoAnswerMessage,
              );
            }
            if (roundToolCalls.isEmpty || finalAnswer) {
              if (!hasCompletion) {
                throw const DirectProviderException(
                  'The Ollama stream has no usable completion content.',
                );
              }
              final usage = _ollamaUsage(terminalEvent);
              if (usage.isNotEmpty) emit(DirectUsageUpdate(usage));
              emitDone();
              transportCompletedCleanly = true;
              break;
            }
            if (!webToolsEnabled && !localToolsEnabled) {
              throw const DirectProviderException(
                kDirectToolCallingUnsupportedMessage,
              );
            }
            conversation.add({
              'role': 'assistant',
              'content': roundContent.toString(),
              if (roundThinking.isNotEmpty)
                'thinking': roundThinking.toString(),
              'tool_calls': [for (final call in roundToolCalls) call.toJson()],
            });
            for (final call in roundToolCalls) {
              final isWebTool =
                  webToolsEnabled &&
                  const {'web_search', 'web_fetch'}.contains(call.name);
              final localDefinition = isWebTool
                  ? null
                  : localTools?.definition(call.name);
              if (localDefinition == null && !isWebTool) {
                throw const DirectProviderException(
                  'The model requested an unavailable local tool.',
                );
              }

              DirectToolResult result;
              Object? eventResult;
              if (localDefinition != null) {
                final approval = localTools!.requestApproval(
                  call.id,
                  localDefinition,
                  call.arguments,
                );
                if (approval.requiresUserDecision) {
                  budget.add(
                    jsonEncode(approval.request.toMetadata('pending')),
                  );
                  emit(DirectMcpApprovalRequested(approval.request));
                }
                final decision = await waitForDirectToolApproval(
                  approval: approval,
                  timeout: toolApprovalTimeout,
                  cancellations: [
                    cancelToken.whenCancel,
                    transportCancelToken.whenCancel,
                  ],
                );
                if (decision == null) break rounds;
                budget.add(
                  jsonEncode(
                    approval.request.toMetadata(
                      directToolApprovalState(decision),
                    ),
                  ),
                );
                emit(
                  DirectMcpApprovalResolved(
                    request: approval.request,
                    decision: decision,
                  ),
                );
                if (cancelToken.isCancelled ||
                    transportCancelToken.isCancelled) {
                  break rounds;
                }
                if (decision == DirectToolApprovalDecision.deny) {
                  result = const DirectToolResult(
                    text: 'The user denied this tool call.',
                    isError: true,
                  );
                  eventResult = result.text;
                } else {
                  emit(
                    DirectToolCallStarted(
                      id: call.id,
                      name: call.name,
                      arguments: call.arguments,
                    ),
                  );
                  try {
                    final executed = await Future.any<DirectToolResult?>([
                      localTools.execute(call.name, call.arguments),
                      cancelToken.whenCancel.then((_) => null),
                      transportCancelToken.whenCancel.then((_) => null),
                    ]);
                    if (executed == null) break rounds;
                    result = executed;
                    eventResult = result.value ?? result.text;
                  } catch (_) {
                    if (cancelToken.isCancelled ||
                        transportCancelToken.isCancelled) {
                      break rounds;
                    }
                    result = const DirectToolResult(
                      text: 'The local tool call failed.',
                      isError: true,
                    );
                    eventResult = result.text;
                  }
                }
              } else {
                emit(
                  DirectToolCallStarted(
                    id: call.id,
                    name: call.name,
                    arguments: call.arguments,
                  ),
                );
                final webResult = await webToolSession.execute(
                  dio: dio,
                  name: call.name,
                  arguments: call.arguments,
                  cancelToken: transportCancelToken,
                );
                result = DirectToolResult(
                  text: webResult.toolMessageContent,
                  isError: webResult.isError,
                );
                eventResult = webResult.value;
              }
              guard.recordResult(isError: result.isError);
              final serialized = result.text;
              budget.add(serialized);
              emit(
                DirectToolCallCompleted(
                  id: call.id,
                  name: call.name,
                  arguments: call.arguments,
                  result: eventResult,
                  isError: result.isError,
                ),
              );
              conversation.add({
                'role': 'tool',
                'tool_name': call.name,
                'content': serialized,
              });
            }
            guard.completeRound();
            if (guard.mustAnswer) {
              final last = conversation.last;
              last['content'] = withDirectFinalAnswerNote(
                last['content'] as String,
              );
            }
          }
          if (!terminalSent && !cancelToken.isCancelled) {
            throw const DirectProviderException(
              'The Ollama stream ended before its done marker.',
            );
          }
          transportCompletedCleanly =
              transportCompletedCleanly || successfulProtocolTerminal;
        } catch (error) {
          final expectedDrainFailure =
              error is DirectStreamDrainException && successfulProtocolTerminal;
          if (!expectedDrainFailure &&
              !cancelToken.isCancelled &&
              !controller.isClosed) {
            final normalized = await normalizeDirectProviderErrorWithBody(
              error,
              sensitiveValues: sensitiveValues,
            );
            final safeMessage = sanitizeDirectProviderErrorMessage(
              normalized.message,
              sensitiveValues: sensitiveValues,
            );
            // The run may have been cancelled while the error body was read.
            if (!cancelToken.isCancelled && !controller.isClosed) {
              emitSafeError(safeMessage, statusCode: normalized.statusCode);
              DebugLogger.error(
                'completion-failed',
                scope: 'direct-connections/ollama',
                error: safeMessage,
              );
            }
          }
        } finally {
          if (!transportCompletedCleanly && !transportCancelToken.isCancelled) {
            transportCancelToken.cancel('completion transport not reusable');
            // Dio observes cancellation through a future callback. Let that
            // callback abort the underlying request before `done` settles.
            await Future<void>.delayed(Duration.zero);
          }
          unawaited(controller.close());
          client.release();
          if (!settled.isCompleted) settled.complete();
        }
      }),
    );

    return DirectCompletionRun(
      id: const Uuid().v4(),
      profileId: profile.id,
      remoteModelId: request.remoteModelId,
      events: splitInlineReasoningTags(controller.stream),
      cancelToken: cancelToken,
      done: settled.future,
    );
  }
}

List<String> _lowercaseStringList(Object? value) {
  if (value is! Iterable) return const <String>[];
  return value
      .map((item) => item.toString().trim().toLowerCase())
      .where((item) => item.isNotEmpty)
      .toList(growable: false);
}

bool _hasVisionMetadata(ollama.ShowResponse response, Object? projectorInfo) {
  if (projectorInfo is Map && projectorInfo.isNotEmpty) return true;
  final modelInfo = response.modelInfo;
  if (modelInfo == null) return false;
  return modelInfo.keys.any((key) {
    final normalized = key.toString().toLowerCase();
    return normalized.contains('.vision.') ||
        normalized.contains('.projector.');
  });
}

/// Normalizes the few catalog fields that older Ollama versions returned with
/// looser JSON types, then delegates the actual model decoding to ollama_dart.
ollama.ModelSummary _decodeModelSummary(Map<String, dynamic> json) {
  final details = json['details'];
  return ollama.ModelSummary.fromJson({
    if (json['name'] != null) 'name': json['name'].toString(),
    if (json['model'] != null) 'model': json['model'].toString(),
    if (json['remote_model'] != null)
      'remote_model': json['remote_model'].toString(),
    if (json['remote_host'] != null)
      'remote_host': json['remote_host'].toString(),
    if (json['modified_at'] != null)
      'modified_at': json['modified_at'].toString(),
    if (json['size'] is int) 'size': json['size'],
    if (json['digest'] != null) 'digest': json['digest'].toString(),
    if (details is Map)
      'details': {
        if (details['format'] != null) 'format': details['format'].toString(),
        if (details['family'] != null) 'family': details['family'].toString(),
        if (details['families'] is Iterable)
          'families': [
            for (final family in details['families'] as Iterable)
              family.toString(),
          ],
        if (details['parameter_size'] != null)
          'parameter_size': details['parameter_size'].toString(),
        if (details['quantization_level'] != null)
          'quantization_level': details['quantization_level'].toString(),
        if (details['parent_model'] != null)
          'parent_model': details['parent_model'].toString(),
      },
  });
}

ollama.ChatStreamEvent _decodeChatStreamEvent(Map<String, dynamic> json) {
  try {
    return ollama.ChatStreamEvent.fromJson(json);
  } catch (error) {
    throw FormatException('Invalid Ollama chat stream event.', error);
  }
}

final class _OllamaShowDetails {
  const _OllamaShowDetails({
    required this.capabilities,
    required this.advertisesVision,
  });

  final List<String> capabilities;
  final bool advertisesVision;
}

final class _OllamaModelCandidate {
  const _OllamaModelCandidate({
    required this.id,
    required this.details,
    required this.families,
    required this.capabilities,
    required this.size,
    required this.modifiedAt,
  });

  final String id;
  final Map<dynamic, dynamic>? details;
  final List<String> families;
  final List<String> capabilities;
  final Object? size;
  final Object? modifiedAt;
}

ollama.ChatMessage _ollamaMessage(DirectChatMessage message) {
  final text = message.parts
      .whereType<DirectTextPart>()
      .map((part) => part.text)
      .join();
  final images = <String>[];
  if (message.role == 'user') {
    for (final part in message.parts.whereType<DirectImagePart>()) {
      final data = part.base64Data;
      if (data == null) {
        throw const DirectProviderException(
          'Ollama image inputs must be base64 data URLs.',
        );
      }
      images.add(data);
    }
  }
  return _DirectOllamaChatMessage(
    rawRole: message.role,
    content: text,
    thinking: message.role == 'assistant' ? message.reasoning : null,
    images: images.isEmpty ? null : images,
  );
}

/// ollama_dart models the roles supported by Ollama itself as an enum. Keep
/// forwarding an extension role used by a compatible proxy while retaining
/// the SDK's message serialization for all standard fields.
final class _DirectOllamaChatMessage extends ollama.ChatMessage {
  _DirectOllamaChatMessage({
    required this.rawRole,
    required super.content,
    super.thinking,
    super.images,
  }) : super(
         role:
             ollama.messageRoleFromNullableString(rawRole.trim()) ??
             ollama.MessageRole.user,
       );

  final String rawRole;

  @override
  Map<String, dynamic> toJson() => {...super.toJson(), 'role': rawRole};
}

Map<String, dynamic> _ollamaUsage(ollama.ChatStreamEvent event) {
  final prompt = event.promptEvalCount;
  final completion = event.evalCount;
  return {
    'prompt_tokens': ?prompt,
    'completion_tokens': ?completion,
    if (prompt != null && completion != null)
      'total_tokens': prompt + completion,
    if (event.totalDuration != null) 'total_duration': event.totalDuration,
    if (event.loadDuration != null) 'load_duration': event.loadDuration,
  };
}

final class _OllamaToolCall {
  const _OllamaToolCall({
    required this.id,
    required this.name,
    required this.arguments,
  });

  final String id;
  final String name;
  final Map<String, dynamic> arguments;

  Map<String, dynamic> toJson() => {
    'type': 'function',
    'function': {'name': name, 'arguments': arguments},
  };
}

List<_OllamaToolCall> _decodeOllamaToolCalls(
  Object? value, {
  required int round,
  required int startingIndex,
}) {
  if (value == null) return const [];
  if (value is! Iterable) {
    throw const FormatException('Invalid Ollama tool-call payload.');
  }
  final calls = <_OllamaToolCall>[];
  for (final rawCall in value) {
    if (rawCall is! Map) {
      throw const FormatException('Invalid Ollama tool call.');
    }
    final function = rawCall['function'];
    if (function is! Map) {
      throw const FormatException('Invalid Ollama tool function.');
    }
    final name = function['name']?.toString().trim() ?? '';
    if (name.isEmpty || name.length > 128) {
      throw const FormatException('Invalid Ollama tool name.');
    }
    final rawArguments = function['arguments'];
    final encodedArguments = rawArguments is String
        ? rawArguments
        : jsonEncode(rawArguments);
    if (utf8.encode(encodedArguments).length > kDirectMaxToolArgumentBytes) {
      throw const DirectProviderException(
        'Provider tool arguments are too large.',
      );
    }
    Object? decodedArguments = rawArguments;
    if (rawArguments is String) {
      try {
        decodedArguments = jsonDecode(rawArguments);
      } catch (error) {
        throw FormatException('Invalid Ollama tool arguments.', error);
      }
    }
    if (decodedArguments is! Map) {
      throw const FormatException('Invalid Ollama tool arguments.');
    }
    final arguments = <String, dynamic>{
      for (final entry in decodedArguments.entries)
        entry.key.toString(): entry.value,
    };
    calls.add(
      _OllamaToolCall(
        id: 'ollama-$round-${startingIndex + calls.length}',
        name: name,
        arguments: arguments,
      ),
    );
  }
  return calls;
}
