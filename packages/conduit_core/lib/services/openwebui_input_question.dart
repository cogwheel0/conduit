import 'package:conduit_core/ports/ui_request_port.dart';

/// Asks the person the text question [data] of an Open WebUI tool (its
/// `input` event) and answers it through [acknowledge].
Future<void> answerOpenWebUiInput(
  UiRequestPort uiRequests,
  Map<String, dynamic> data,
  void Function(dynamic response) acknowledge,
) async {
  final input = switch (data['input']) {
    final Map<dynamic, dynamic> input => input,
    _ => null,
  };
  final rawOptions = input?['options'] ?? data['options'];
  final response = await uiRequests.promptForText(
    title: data['title']?.toString() ?? 'Input Required',
    message: data['message']?.toString() ?? '',
    placeholder: data['placeholder']?.toString(),
    initialValue: data['value']?.toString(),
    inputType: switch ((input?['type'] ?? data['type'])?.toString()) {
      'password' => UiTextInputType.password,
      'select' => UiTextInputType.select,
      _ => UiTextInputType.text,
    },
    options: [
      for (final option in rawOptions is List ? rawOptions : const [])
        if (option is String)
          UiSelectOption(value: option, label: option)
        else if (option is Map && option['value'] is String)
          UiSelectOption(
            value: option['value'] as String,
            label: (option['label'] ?? option['value']).toString(),
          ),
    ],
    confirmLabel: data['confirm_text']?.toString(),
    cancelLabel: data['cancel_text']?.toString(),
  );
  try {
    acknowledge(response);
  } catch (_) {}
}
