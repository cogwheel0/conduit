import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/src/hint_lines.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'package:conduit_core/utils/prompt_variable_parser.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/conduit_input_styles.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/adaptive_dropdown_field.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';

/// A dialog that collects user input for prompt variables.
///
/// Displays input fields for each variable based on their type (text, textarea,
/// select, number) and validates required fields before submission.
class PromptVariableDialog extends StatefulWidget {
  const PromptVariableDialog({
    super.key,
    required this.variables,
    required this.promptTitle,
  });

  /// The variables that require user input.
  final List<PromptVariable> variables;

  /// The title of the prompt being used.
  final String promptTitle;

  /// Shows the dialog and returns a map of variable name to user-provided value.
  /// Returns null if the user cancels the dialog.
  static Future<Map<String, String>?> show(
    BuildContext context, {
    required List<PromptVariable> variables,
    required String promptTitle,
  }) {
    return ThemedDialogs.showCustom<Map<String, String>>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) =>
          PromptVariableDialog(variables: variables, promptTitle: promptTitle),
    );
  }

  @override
  State<PromptVariableDialog> createState() => _PromptVariableDialogState();
}

class _PromptVariableDialogState extends State<PromptVariableDialog> {
  late final Map<String, TextEditingController> _controllers;
  late final Map<String, String?> _selectValues;
  final _formKey = GlobalKey<FormState>();
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    _controllers = {};
    _selectValues = {};

    for (final variable in widget.variables) {
      if (variable.type == PromptVariableType.select) {
        _selectValues[variable.name] = variable.defaultValue;
      } else {
        _controllers[variable.name] = TextEditingController(
          text: variable.defaultValue ?? '',
        );
      }
    }
  }

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  void _submit() {
    if (_isSubmitting) return;

    if (!_formKey.currentState!.validate()) {
      return;
    }

    setState(() => _isSubmitting = true);

    final values = <String, String>{};
    for (final variable in widget.variables) {
      if (variable.type == PromptVariableType.select) {
        values[variable.name] = _selectValues[variable.name] ?? '';
      } else {
        values[variable.name] = _controllers[variable.name]?.text ?? '';
      }
    }

    Navigator.of(context).pop(values);
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;

    return AlertDialog(
      backgroundColor: theme.surfaceBackground,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppBorderRadius.dialog),
      ),
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.promptTitle.isNotEmpty
                ? widget.promptTitle
                : l10n.promptVariablesTitle,
            style: AppTypography.titleMediumStyle.copyWith(
              color: theme.textPrimary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: Spacing.xs),
          Text(
            l10n.promptVariablesDescription,
            style: AppTypography.bodySmallStyle.copyWith(
              color: theme.textSecondary,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: Form(
          key: _formKey,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < widget.variables.length; i++) ...[
                  if (i > 0) const SizedBox(height: Spacing.md),
                  _buildField(widget.variables[i]),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        AdaptiveButton(
          onPressed: () => Navigator.of(context).pop(null),
          label: l10n.cancel,
          textColor: theme.textSecondary,
          style: AdaptiveButtonStyle.plain,
        ),
        AdaptiveButton(
          onPressed: _isSubmitting ? null : _submit,
          label: l10n.continueAction,
          textColor: _isSubmitting ? theme.textSecondary : theme.accentText,
          style: AdaptiveButtonStyle.plain,
        ),
      ],
    );
  }

  Widget _buildField(PromptVariable variable) {
    final theme = context.conduitTheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                variable.displayLabel,
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.textPrimary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            if (variable.isRequired)
              Text(
                ' *',
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.error,
                  fontWeight: FontWeight.w500,
                ),
              ),
          ],
        ),
        const SizedBox(height: Spacing.xs),
        _buildInputWidget(variable),
      ],
    );
  }

  Widget _buildInputWidget(PromptVariable variable) {
    switch (variable.type) {
      case PromptVariableType.textarea:
        return _buildTextareaField(variable);
      case PromptVariableType.select:
        return _buildSelectField(variable);
      case PromptVariableType.number:
        return _buildNumberField(variable);
      case PromptVariableType.text:
        return _buildTextField(variable);
    }
  }

  Widget _buildTextField(PromptVariable variable) {
    final field = _buildPlainTextField(variable);
    final suggestions = variable.options
        .where((option) => option.isNotEmpty)
        .toList(growable: false);
    if (suggestions.isEmpty) return field;
    // An editable choice: any answer may be typed, and a suggestion fills
    // the field in one tap.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        field,
        const SizedBox(height: Spacing.xs),
        Wrap(
          spacing: Spacing.xs,
          runSpacing: Spacing.xs,
          children: [
            for (final suggestion in suggestions)
              AdaptiveChip.action(
                label: Text(suggestion),
                onPressed: () {
                  final controller = _controllers[variable.name];
                  if (controller == null) return;
                  controller.text = suggestion;
                  controller.selection = TextSelection.collapsed(
                    offset: suggestion.length,
                  );
                },
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildPlainTextField(PromptVariable variable) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;

    final lines = HintLines(context, hint: variable.placeholder, maxLines: 1);
    return TextFormField(
      controller: _controllers[variable.name],
      magnifierConfiguration: nativeIosTextMagnifierConfiguration,
      style: AppTypography.bodyMediumStyle.copyWith(color: theme.inputText),
      maxLines: lines.maxLines,
      minLines: lines.minLines,
      keyboardType: lines.keyboardType,
      inputFormatters: lines.inputFormatters,
      decoration: context.conduitInputStyles
          .standard(hint: variable.placeholder)
          .copyWith(maintainHintSize: lines.maintainHintSize),
      validator: (value) {
        if (variable.isRequired && (value == null || value.trim().isEmpty)) {
          return l10n.requiredFieldHelper;
        }
        return null;
      },
      onFieldSubmitted: (_) => _submit(),
    );
  }

  Widget _buildTextareaField(PromptVariable variable) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;

    return TextFormField(
      controller: _controllers[variable.name],
      magnifierConfiguration: nativeIosTextMagnifierConfiguration,
      style: AppTypography.bodyMediumStyle.copyWith(color: theme.inputText),
      decoration: context.conduitInputStyles.standard(
        hint: variable.placeholder,
      ),
      minLines: 3,
      maxLines: 6,
      validator: (value) {
        if (variable.isRequired && (value == null || value.trim().isEmpty)) {
          return l10n.requiredFieldHelper;
        }
        return null;
      },
    );
  }

  Widget _buildSelectField(PromptVariable variable) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;
    final options = variable.options;

    return AdaptiveDropdownField<String?>(
      value: _selectValues[variable.name],
      semanticLabel: variable.displayLabel,
      decoration: context.conduitInputStyles.standard(
        hint: variable.placeholder,
      ),
      textStyle: AppTypography.bodyMediumStyle.copyWith(color: theme.inputText),
      options: [
        for (final option in options)
          AdaptiveDropdownOption<String?>(value: option, label: option),
      ],
      onChanged: (value) {
        setState(() {
          _selectValues[variable.name] = value;
        });
      },
      validator: (value) {
        if (variable.isRequired && (value == null || value.isEmpty)) {
          return l10n.requiredFieldHelper;
        }
        return null;
      },
    );
  }

  Widget _buildNumberField(PromptVariable variable) {
    final theme = context.conduitTheme;
    final l10n = AppLocalizations.of(context)!;

    final lines = HintLines(
      context,
      hint: variable.placeholder,
      maxLines: 1,
      keyboardType: TextInputType.numberWithOptions(
        decimal: variable.step != null && variable.step! < 1,
        signed: variable.min != null && variable.min! < 0,
      ),
      inputFormatters: [FilteringTextInputFormatter.allow(RegExp(r'[\d.-]'))],
    );
    return TextFormField(
      controller: _controllers[variable.name],
      magnifierConfiguration: nativeIosTextMagnifierConfiguration,
      style: AppTypography.bodyMediumStyle.copyWith(color: theme.inputText),
      maxLines: lines.maxLines,
      minLines: lines.minLines,
      keyboardType: lines.keyboardType,
      inputFormatters: lines.inputFormatters,
      decoration: context.conduitInputStyles
          .standard(hint: variable.placeholder)
          .copyWith(maintainHintSize: lines.maintainHintSize),
      validator: (value) {
        if (variable.isRequired && (value == null || value.trim().isEmpty)) {
          return l10n.requiredFieldHelper;
        }
        if (value != null && value.isNotEmpty) {
          final num = double.tryParse(value);
          if (num == null) {
            return l10n.validationFormatError;
          }
          if (variable.min != null && num < variable.min!) {
            return l10n.promptVariableNumberMin(variable.min!);
          }
          if (variable.max != null && num > variable.max!) {
            return l10n.promptVariableNumberMax(variable.max!);
          }
        }
        return null;
      },
      onFieldSubmitted: (_) => _submit(),
    );
  }
}
