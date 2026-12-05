import 'dart:convert';

// The tool-result helpers below follow the mobile renderer, which follows
// Open WebUI's `ToolCallDisplay.svelte`.

Object? parseToolResultJson(String input) {
  if (input.isEmpty) return '';
  try {
    final decoded = json.decode(input);
    if (decoded is String && decoded != input) {
      return parseToolResultJson(decoded);
    }
    return decoded;
  } catch (_) {
    return input;
  }
}

const Set<String> _toolResultTextPartTypes = {
  'input_text',
  'output_text',
  'text',
};

/// The text of a tool result that is a list of content parts, as Open WebUI's
/// `getToolResultText` shows a `function_call_output`; null for any other
/// shape.
String? toolResultPartsText(
  Object? result, {
  required bool structuredOpenWebUi,
}) {
  if (result is! List) return null;
  if (result.isEmpty) return structuredOpenWebUi ? '' : null;
  final text = StringBuffer();
  var hasTextPart = false;
  for (final part in result) {
    if (part is! Map) {
      if (structuredOpenWebUi) continue;
      return null;
    }
    final type = part['type'];
    if (type == 'input_image') continue;
    if (!structuredOpenWebUi &&
        !part.containsKey('text') &&
        !_toolResultTextPartTypes.contains(type)) {
      return null;
    }
    final value = part['text'];
    if (value is String) {
      text.write(value);
    } else if (value is num || value is bool) {
      text.write(value.toString());
    } else if (value != null) {
      return null;
    }
    hasTextPart = true;
  }
  return hasTextPart || structuredOpenWebUi ? text.toString() : null;
}

/// Whether a tool result reads as an error, as Open WebUI's
/// `ToolCallDisplay.svelte` `isToolResultError` decides.
bool isToolErrorValue(Object? result) {
  if (result is String) {
    final text = result.trim().toLowerCase();
    if (text.startsWith('error:') ||
        text.startsWith('exception:') ||
        text.startsWith('traceback') ||
        text.startsWith('http error!')) {
      return true;
    }
    result = parseToolResultJson(result);
  }
  if (result is! Map) return false;
  bool hasValue(Object? value) =>
      value is String ? value.trim().isNotEmpty : value is Map || value is List;
  if (hasValue(result['error'])) return true;
  final status = result['status']?.toString().trim().toLowerCase();
  if (status == 'error' || status == 'failed') return true;
  return (result['success'] == false || result['ok'] == false) &&
      hasValue(result['message']);
}

/// [result], a tool call's `result` attribute as written, as Open WebUI
/// shows it: the text of its parts when it is a list of content parts
/// (pictures left out), else as written. [status] is the call's `status`
/// attribute, which only Open WebUI 0.13's structured output writes.
///
/// Only a list of content parts is read as parts: any other list (numbers,
/// strings, nested lists, a part beside a number, a tool's own records such
/// as `[{"name": "Harbour"}]`) is shown as written, where the web's
/// `getToolResultText` would show nothing of it.
String toolResultText(String result, {String? status}) {
  final parsed = parseToolResultJson(result);
  if (parsed is! List || !parsed.every(_isContentPart)) return result;
  return toolResultPartsText(parsed, structuredOpenWebUi: status != null) ??
      result;
}

/// Whether [value] is one part of a result's content: an object holding
/// `text`, or typed as the Responses API types its parts (`input_text`,
/// `output_text`, `input_image`, `input_file`, …) or as plain `text`.
bool _isContentPart(Object? value) {
  if (value is! Map) return false;
  if (value.containsKey('text')) return true;
  final type = value['type'];
  return type is String &&
      (type == 'text' ||
          type.startsWith('input_') ||
          type.startsWith('output_'));
}
