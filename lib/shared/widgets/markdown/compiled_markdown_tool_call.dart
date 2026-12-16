import 'dart:convert';

import 'package:flutter/foundation.dart';

@immutable
class CompiledMarkdownToolCallArgumentEntry {
  const CompiledMarkdownToolCallArgumentEntry({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  int get weight => label.length + value.length;

  Map<String, Object?> toMap() => <String, Object?>{
    'label': label,
    'value': value,
  };

  factory CompiledMarkdownToolCallArgumentEntry.fromMap(
    Map<String, Object?> map,
  ) => CompiledMarkdownToolCallArgumentEntry(
    label: (map['label'] ?? '') as String,
    value: (map['value'] ?? '') as String,
  );

  @override
  bool operator ==(Object other) =>
      other is CompiledMarkdownToolCallArgumentEntry &&
      other.label == label &&
      other.value == value;

  @override
  int get hashCode => Object.hash(label, value);
}

@immutable
class CompiledMarkdownToolCallData {
  CompiledMarkdownToolCallData({
    required this.argumentsText,
    required this.resultText,
    required List<CompiledMarkdownToolCallArgumentEntry> argumentEntries,
    this.argumentsCode = '',
    this.resultCode = '',
    this.resultDisplayText = '',
    this.isError = false,
    required List<String> embedSources,
    required List<String> imageUrls,
    List<Map<String, Object?>> mcpApps = const [],
    this.runningLabel = '',
    this.completedLabel = '',
    this.toolId = '',
    this.callId = '',
  }) : argumentEntries =
           List<CompiledMarkdownToolCallArgumentEntry>.unmodifiable(
             argumentEntries,
           ),
       embedSources = List<String>.unmodifiable(embedSources),
       imageUrls = List<String>.unmodifiable(imageUrls),
       mcpApps = List<Map<String, Object?>>.unmodifiable(mcpApps);

  final String argumentsText;
  final String resultText;
  final List<CompiledMarkdownToolCallArgumentEntry> argumentEntries;
  final String argumentsCode;
  final String resultCode;
  final String resultDisplayText;
  final bool isError;
  final List<String> embedSources;
  final List<String> imageUrls;

  /// MCP Apps the tool call showed (Open WebUI 0.13), as their embed objects.
  final List<Map<String, Object?>> mcpApps;

  /// The call's readable labels from Open WebUI 0.13.1's tool call labels:
  /// what it is doing and what it did, or empty without one.
  final String runningLabel;
  final String completedLabel;

  /// The server's id for one of its own tools (`tool_id`), or empty.
  final String toolId;

  /// The call's own id (`id`), or empty.
  final String callId;

  /// [mcpApps] encoded once, for equality and weight: an app carries its whole
  /// tool result.
  late final String _mcpAppsSignature = mcpApps.isEmpty
      ? ''
      : jsonEncode(mcpApps);

  bool get hasEmbeds => embedSources.isNotEmpty || mcpApps.isNotEmpty;

  bool get hasImages => imageUrls.isNotEmpty;

  bool get hasDeferredPreviewContent => hasEmbeds || hasImages;

  bool get hasExpandableContent =>
      argumentsText.trim().isNotEmpty || resultText.trim().isNotEmpty;

  int get weight =>
      argumentsText.length +
      resultText.length +
      argumentsCode.length +
      resultCode.length +
      resultDisplayText.length +
      argumentEntries.fold<int>(0, (sum, entry) => sum + entry.weight) +
      embedSources.fold<int>(0, (sum, entry) => sum + entry.length) +
      imageUrls.fold<int>(0, (sum, entry) => sum + entry.length) +
      _mcpAppsSignature.length +
      runningLabel.length +
      completedLabel.length +
      toolId.length +
      callId.length;

  Map<String, Object?> toMap() => <String, Object?>{
    'argumentsText': argumentsText,
    'resultText': resultText,
    'argumentEntries': argumentEntries
        .map((entry) => entry.toMap())
        .toList(growable: false),
    'argumentsCode': argumentsCode,
    'resultCode': resultCode,
    'resultDisplayText': resultDisplayText,
    'isError': isError,
    'embedSources': embedSources,
    'imageUrls': imageUrls,
    'mcpApps': mcpApps,
    'runningLabel': runningLabel,
    'completedLabel': completedLabel,
    'toolId': toolId,
    'callId': callId,
  };

  factory CompiledMarkdownToolCallData.fromMap(Map<String, Object?> map) {
    final argumentEntries =
        (map['argumentEntries'] as List<dynamic>? ?? const <dynamic>[])
            .cast<Map<Object?, Object?>>()
            .map(
              (entry) => CompiledMarkdownToolCallArgumentEntry.fromMap(
                entry.cast<String, Object?>(),
              ),
            )
            .toList(growable: false);
    return CompiledMarkdownToolCallData(
      argumentsText: (map['argumentsText'] ?? '') as String,
      resultText: (map['resultText'] ?? '') as String,
      argumentEntries: argumentEntries,
      argumentsCode: (map['argumentsCode'] ?? '') as String,
      resultCode: (map['resultCode'] ?? '') as String,
      resultDisplayText: (map['resultDisplayText'] ?? '') as String,
      isError: map['isError'] == true,
      embedSources:
          ((map['embedSources'] as List<dynamic>? ?? const <dynamic>[]))
              .map((value) => value.toString())
              .toList(growable: false),
      imageUrls: ((map['imageUrls'] as List<dynamic>? ?? const <dynamic>[]))
          .map((value) => value.toString())
          .toList(growable: false),
      mcpApps: [
        for (final app in map['mcpApps'] as List<dynamic>? ?? const [])
          if (app is Map) app.cast<String, Object?>(),
      ],
      runningLabel: (map['runningLabel'] ?? '') as String,
      completedLabel: (map['completedLabel'] ?? '') as String,
      toolId: (map['toolId'] ?? '') as String,
      callId: (map['callId'] ?? '') as String,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is CompiledMarkdownToolCallData &&
        other.argumentsText == argumentsText &&
        other.resultText == resultText &&
        listEquals(other.argumentEntries, argumentEntries) &&
        other.argumentsCode == argumentsCode &&
        other.resultCode == resultCode &&
        other.resultDisplayText == resultDisplayText &&
        other.isError == isError &&
        listEquals(other.embedSources, embedSources) &&
        listEquals(other.imageUrls, imageUrls) &&
        other._mcpAppsSignature == _mcpAppsSignature &&
        other.runningLabel == runningLabel &&
        other.completedLabel == completedLabel &&
        other.toolId == toolId &&
        other.callId == callId;
  }

  @override
  int get hashCode => Object.hash(
    argumentsText,
    resultText,
    Object.hashAll(argumentEntries),
    argumentsCode,
    resultCode,
    resultDisplayText,
    isError,
    Object.hashAll(embedSources),
    Object.hashAll(imageUrls),
    _mcpAppsSignature,
    runningLabel,
    completedLabel,
    toolId,
    callId,
  );
}
