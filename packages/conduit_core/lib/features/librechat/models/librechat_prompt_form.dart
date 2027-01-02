import 'dart:convert';

import 'package:conduit_core/features/librechat/models/librechat_prompts.dart';
import 'package:conduit_core/utils/prompt_variable_parser.dart';

/// The composer's optional text fields, keyed by the exact LibreChat token.
/// Distinct tokens can have the same label but must accept separate answers.
final class LibreChatPromptForm {
  LibreChatPromptForm._(this._text, this._fields);

  final String _text;
  final Map<String, PromptVariable> _fields;

  List<PromptVariable> get fields => _fields.values.toList(growable: false);

  factory LibreChatPromptForm(String text) {
    final variables = libreChatPromptVariables(text);
    final names = <String>{};
    final fields = <String, PromptVariable>{};
    for (final variable in variables) {
      var name = variable.name.isEmpty ? 'value' : variable.name;
      for (var suffix = 2; !names.add(name); suffix++) {
        name = '${variable.name} $suffix';
      }
      // LibreChat's choices are suggestions: any answer may be typed. The
      // field is text, prefilled with the first choice, with the choices
      // offered under it.
      final options = variable.options
          .where((option) => option.isNotEmpty)
          .toList(growable: false);
      fields[variable.token] = PromptVariable(
        fullMatch: '{{${variable.token}}}',
        name: name,
        type: PromptVariableType.text,
        // Optional, as on LibreChat: a blank left unanswered stays in the
        // prompt, to fill in before sending.
        properties: {
          if (options.isNotEmpty) 'options': jsonEncode(options),
          if (options.isNotEmpty) 'default': options.first,
          if (options.isNotEmpty) 'placeholder': options.join(' | '),
        },
        start: 0,
        end: 0,
      );
    }

    return LibreChatPromptForm._(text, fields);
  }

  String fill(Map<String, String> answers, {String? userName}) =>
      fillLibreChatPrompt(
        _text,
        userName: userName,
        values: {
          for (final entry in _fields.entries)
            if (answers[entry.value.name] case final answer?
                when answer.isNotEmpty)
              entry.key: answer,
        },
      );
}
