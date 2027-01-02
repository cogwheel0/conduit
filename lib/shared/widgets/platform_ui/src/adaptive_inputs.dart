import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'platform_ui_capabilities.dart';
import 'hint_lines.dart';
import 'ios_text_magnifier.dart';
import 'placeholder_caret_gap.dart';

export 'package:material_ui/material_ui.dart' show InputBorder, InputDecoration;

class AdaptiveTextField extends StatelessWidget {
  const AdaptiveTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.placeholder,
    this.keyboardType,
    this.textInputAction,
    this.textCapitalization = TextCapitalization.none,
    this.style,
    this.textAlign = TextAlign.start,
    this.maxLines = 1,
    this.minLines,
    this.maxLength,
    this.maxLengthEnforcement,
    this.obscureText = false,
    this.autocorrect = true,
    this.enableSuggestions = true,
    this.smartDashesType,
    this.smartQuotesType,
    this.autofillHints = const <String>[],
    this.autofocus = false,
    this.enabled = true,
    this.readOnly = false,
    this.prefix,
    this.suffix,
    this.prefixIcon,
    this.suffixIcon,
    this.onChanged,
    this.onSubmitted,
    this.onTap,
    this.inputFormatters,
    this.padding,
    this.decoration,
    this.cupertinoDecoration,
    this.wrapsHint = true,
  });

  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? placeholder;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final TextCapitalization textCapitalization;
  final TextStyle? style;
  final TextAlign textAlign;
  final int? maxLines;
  final int? minLines;
  final int? maxLength;

  /// How [maxLength] limits what is typed; the platform's default when null.
  /// [MaxLengthEnforcement.none] keeps Android's counter for a field whose
  /// own formatter is its limit.
  final MaxLengthEnforcement? maxLengthEnforcement;
  final bool obscureText;
  final bool autocorrect;
  final bool enableSuggestions;

  /// Whether dashes and quotes typed are made typographic; the platform's
  /// default when null. Code turns both off.
  final SmartDashesType? smartDashesType;
  final SmartQuotesType? smartQuotesType;

  /// What AutoFill may fill or offer to save in the field. Empty (the
  /// default) lets the platform judge from the field; null keeps it out of
  /// AutoFill altogether.
  final Iterable<String>? autofillHints;
  final bool autofocus;
  final bool enabled;
  final bool readOnly;
  final Widget? prefix;
  final Widget? suffix;
  final Widget? prefixIcon;
  final Widget? suffixIcon;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onTap;
  final List<TextInputFormatter>? inputFormatters;
  final EdgeInsetsGeometry? padding;
  final InputDecoration? decoration;
  final BoxDecoration? cupertinoDecoration;

  /// Whether the field may take more lines for its hint at a large text size.
  /// Not where its height is fixed.
  final bool wrapsHint;

  @override
  Widget build(BuildContext context) {
    final hint = PlatformUiCapabilities.isIOS
        ? placeholder ?? decoration?.hintText
        : decoration?.hintText ?? placeholder;
    final lines = HintLines(
      context,
      hint: wrapsHint ? hint : null,
      maxLines: maxLines,
      minLines: minLines,
      obscureText: obscureText,
      keyboardType: keyboardType,
      inputFormatters: inputFormatters,
    );
    if (!PlatformUiCapabilities.isIOS) {
      final effectiveDecoration = (decoration ?? const InputDecoration())
          .copyWith(
            hintText: hint,
            maintainHintSize: lines.maintainHintSize,
            prefix: prefix ?? decoration?.prefix,
            suffix: suffix ?? decoration?.suffix,
            prefixIcon: prefixIcon ?? decoration?.prefixIcon,
            suffixIcon: suffixIcon ?? decoration?.suffixIcon,
            contentPadding: padding ?? decoration?.contentPadding,
          );
      return TextField(
        controller: controller,
        focusNode: focusNode,
        decoration: effectiveDecoration,
        keyboardType: lines.keyboardType,
        textInputAction: textInputAction,
        textCapitalization: textCapitalization,
        magnifierConfiguration: nativeIosTextMagnifierConfiguration,
        style: style,
        textAlign: textAlign,
        maxLines: lines.maxLines,
        minLines: lines.minLines,
        maxLength: maxLength,
        maxLengthEnforcement: maxLengthEnforcement,
        obscureText: obscureText,
        autocorrect: autocorrect,
        enableSuggestions: enableSuggestions,
        smartDashesType: smartDashesType,
        smartQuotesType: smartQuotesType,
        autofillHints: autofillHints,
        autofocus: autofocus,
        enabled: enabled,
        readOnly: readOnly,
        onChanged: onChanged,
        onSubmitted: onSubmitted,
        onTap: onTap,
        inputFormatters: lines.inputFormatters,
      );
    }
    final field = CupertinoTextField(
      controller: controller,
      focusNode: focusNode,
      placeholder: maybePlaceholderClearOfCaret(
        hint,
        textAlign: textAlign,
        textScaler: MediaQuery.textScalerOf(context),
      ),
      keyboardType: lines.keyboardType,
      textInputAction: textInputAction,
      textCapitalization: textCapitalization,
      magnifierConfiguration: nativeIosTextMagnifierConfiguration,
      style: style,
      textAlign: textAlign,
      textAlignVertical: lines.textAlignVertical,
      maxLines: lines.maxLines,
      minLines: lines.minLines,
      maxLength: maxLength,
      maxLengthEnforcement: maxLengthEnforcement,
      obscureText: obscureText,
      autocorrect: autocorrect,
      enableSuggestions: enableSuggestions,
      smartDashesType: smartDashesType,
      smartQuotesType: smartQuotesType,
      autofillHints: autofillHints,
      autofocus: autofocus,
      enabled: enabled,
      readOnly: readOnly,
      prefix:
          prefix ??
          decoration?.prefix ??
          _paddedIcon(prefixIcon ?? decoration?.prefixIcon),
      suffix:
          suffix ??
          decoration?.suffix ??
          _paddedIcon(suffixIcon ?? decoration?.suffixIcon),
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      onTap: onTap,
      inputFormatters: lines.inputFormatters,
      padding: padding ?? const EdgeInsets.all(12),
      decoration:
          cupertinoDecoration ??
          _filledBox(decoration) ??
          BoxDecoration(
            color: CupertinoColors.tertiarySystemBackground.resolveFrom(
              context,
            ),
            borderRadius: BorderRadius.circular(8),
          ),
    );
    // With an error or without, so that the field keeps its focus as one comes
    // and goes.
    if (decoration == null) return field;
    final error = decoration!.errorText;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        field,
        if (error != null)
          Semantics(
            container: true,
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
              child: Text(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error)
                    .merge(decoration!.errorStyle),
              ),
            ),
          ),
      ],
    );
  }

  /// The fill and outline of [decoration], where it has both: the system's own fill is
  /// white on a white page.
  static BoxDecoration? _filledBox(InputDecoration? decoration) {
    final border = decoration?.errorText == null
        ? decoration?.enabledBorder
        : decoration?.errorBorder;
    if (decoration?.filled != true || border is! OutlineInputBorder) {
      return null;
    }
    return BoxDecoration(
      color: decoration!.fillColor,
      border: Border.fromBorderSide(border.borderSide),
      borderRadius: border.borderRadius,
    );
  }

  static Widget? _paddedIcon(Widget? icon) {
    if (icon == null) return null;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: icon,
    );
  }
}

class AdaptiveTextFormField extends StatefulWidget {
  const AdaptiveTextFormField({
    super.key,
    this.controller,
    this.focusNode,
    this.placeholder,
    this.initialValue,
    this.keyboardType,
    this.textInputAction,
    this.textCapitalization = TextCapitalization.none,
    this.style,
    this.textAlign = TextAlign.start,
    this.maxLines = 1,
    this.minLines,
    this.maxLength,
    this.obscureText = false,
    this.autocorrect = true,
    this.autofocus = false,
    this.enabled = true,
    this.readOnly = false,
    this.prefix,
    this.suffix,
    this.prefixIcon,
    this.suffixIcon,
    this.onChanged,
    this.onSubmitted,
    this.onTap,
    this.onSaved,
    this.validator,
    this.inputFormatters,
    this.padding,
    this.decoration,
    this.cupertinoDecoration,
    this.autovalidateMode,
    this.onTapOutside,
    this.autofillHints,
  });

  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? placeholder;
  final String? initialValue;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final TextCapitalization textCapitalization;
  final TextStyle? style;
  final TextAlign textAlign;
  final int? maxLines;
  final int? minLines;
  final int? maxLength;
  final bool obscureText;
  final bool autocorrect;
  final bool autofocus;
  final bool enabled;
  final bool readOnly;
  final Widget? prefix;
  final Widget? suffix;
  final Widget? prefixIcon;
  final Widget? suffixIcon;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onTap;
  final FormFieldSetter<String>? onSaved;
  final FormFieldValidator<String>? validator;
  final List<TextInputFormatter>? inputFormatters;
  final EdgeInsetsGeometry? padding;
  final InputDecoration? decoration;
  final BoxDecoration? cupertinoDecoration;
  final AutovalidateMode? autovalidateMode;
  final TapRegionCallback? onTapOutside;
  final Iterable<String>? autofillHints;

  @override
  State<AdaptiveTextFormField> createState() => _AdaptiveTextFormFieldState();
}

class _AdaptiveTextFormFieldState extends State<AdaptiveTextFormField> {
  final _formFieldKey = GlobalKey<FormFieldState<String>>();
  TextEditingController? _internalController;
  late String _initialValue;

  TextEditingController get _effectiveController =>
      widget.controller ?? _internalController!;

  @override
  void initState() {
    super.initState();
    _initialValue = widget.controller?.text ?? widget.initialValue ?? '';
    if (widget.controller == null) {
      _internalController = TextEditingController(text: _initialValue);
    }
    _effectiveController.addListener(_syncControllerValue);
  }

  @override
  void didUpdateWidget(covariant AdaptiveTextFormField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.controller, widget.controller)) {
      if (widget.controller == null &&
          oldWidget.initialValue != widget.initialValue) {
        _initialValue = widget.initialValue ?? '';
      }
      return;
    }

    final previousController = oldWidget.controller ?? _internalController!;
    previousController.removeListener(_syncControllerValue);
    final currentValue = _formFieldKey.currentState?.value ?? '';
    if (widget.controller == null) {
      _internalController = TextEditingController(text: currentValue);
      _initialValue = widget.initialValue ?? currentValue;
    } else {
      _internalController?.dispose();
      _internalController = null;
      _initialValue = widget.controller!.text;
    }
    _effectiveController.addListener(_syncControllerValue);
    _syncControllerValue();
  }

  @override
  void dispose() {
    _effectiveController.removeListener(_syncControllerValue);
    _internalController?.dispose();
    super.dispose();
  }

  void _syncControllerValue() {
    final value = _effectiveController.text;
    if (_formFieldKey.currentState?.value == value) return;
    _formFieldKey.currentState?.didChange(value);
  }

  void _resetController() {
    _effectiveController.value = TextEditingValue(
      text: _initialValue,
      selection: TextSelection.collapsed(offset: _initialValue.length),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hint = PlatformUiCapabilities.isIOS
        ? widget.placeholder ?? widget.decoration?.hintText
        : widget.decoration?.hintText ?? widget.placeholder;
    final lines = HintLines(
      context,
      hint: hint,
      maxLines: widget.maxLines,
      minLines: widget.minLines,
      obscureText: widget.obscureText,
      keyboardType: widget.keyboardType,
      inputFormatters: widget.inputFormatters,
    );
    if (!PlatformUiCapabilities.isIOS) {
      return TextFormField(
        key: _formFieldKey,
        controller: _effectiveController,
        focusNode: widget.focusNode,
        decoration: (widget.decoration ?? const InputDecoration()).copyWith(
          hintText: hint,
          maintainHintSize: lines.maintainHintSize,
          prefix: widget.prefix ?? widget.decoration?.prefix,
          suffix: widget.suffix ?? widget.decoration?.suffix,
          prefixIcon: widget.prefixIcon ?? widget.decoration?.prefixIcon,
          suffixIcon: widget.suffixIcon ?? widget.decoration?.suffixIcon,
          contentPadding: widget.padding ?? widget.decoration?.contentPadding,
        ),
        keyboardType: lines.keyboardType,
        textInputAction: widget.textInputAction,
        textCapitalization: widget.textCapitalization,
        magnifierConfiguration: nativeIosTextMagnifierConfiguration,
        style: widget.style,
        textAlign: widget.textAlign,
        maxLines: lines.maxLines,
        minLines: lines.minLines,
        maxLength: widget.maxLength,
        obscureText: widget.obscureText,
        autocorrect: widget.autocorrect,
        autofocus: widget.autofocus,
        enabled: widget.enabled,
        readOnly: widget.readOnly,
        onChanged: widget.onChanged,
        onFieldSubmitted: widget.onSubmitted,
        onTap: widget.onTap,
        onSaved: widget.onSaved,
        validator: widget.validator,
        inputFormatters: lines.inputFormatters,
        autovalidateMode: widget.autovalidateMode,
        onTapOutside: widget.onTapOutside,
        autofillHints: widget.autofillHints,
      );
    }

    return FormField<String>(
      key: _formFieldKey,
      enabled: widget.enabled,
      initialValue: _initialValue,
      onSaved: widget.onSaved,
      onReset: _resetController,
      validator: widget.validator,
      autovalidateMode: widget.autovalidateMode ?? AutovalidateMode.disabled,
      builder: (field) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CupertinoTextField(
            controller: _effectiveController,
            focusNode: widget.focusNode,
            placeholder: maybePlaceholderClearOfCaret(
              hint,
              textAlign: widget.textAlign,
              textScaler: MediaQuery.textScalerOf(context),
            ),
            keyboardType: lines.keyboardType,
            textInputAction: widget.textInputAction,
            textCapitalization: widget.textCapitalization,
            magnifierConfiguration: nativeIosTextMagnifierConfiguration,
            style: widget.style,
            textAlign: widget.textAlign,
            textAlignVertical: lines.textAlignVertical,
            maxLines: lines.maxLines,
            minLines: lines.minLines,
            maxLength: widget.maxLength,
            obscureText: widget.obscureText,
            autocorrect: widget.autocorrect,
            autofocus: widget.autofocus,
            enabled: widget.enabled,
            readOnly: widget.readOnly,
            prefix:
                widget.prefix ??
                widget.decoration?.prefix ??
                AdaptiveTextField._paddedIcon(
                  widget.prefixIcon ?? widget.decoration?.prefixIcon,
                ),
            suffix:
                widget.suffix ??
                widget.decoration?.suffix ??
                AdaptiveTextField._paddedIcon(
                  widget.suffixIcon ?? widget.decoration?.suffixIcon,
                ),
            onChanged: (value) {
              field.didChange(value);
              widget.onChanged?.call(value);
            },
            onSubmitted: widget.onSubmitted,
            onTap: widget.onTap,
            inputFormatters: lines.inputFormatters,
            padding: widget.padding ?? const EdgeInsets.all(12),
            decoration:
                widget.cupertinoDecoration ??
                BoxDecoration(
                  color: CupertinoColors.tertiarySystemBackground.resolveFrom(
                    context,
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
            onTapOutside: widget.onTapOutside,
            autofillHints: widget.autofillHints,
          ),
          if (field.hasError)
            Padding(
              padding: const EdgeInsets.only(top: 6, left: 6),
              child: Text(
                field.errorText ?? '',
                style: const TextStyle(
                  color: CupertinoColors.systemRed,
                  fontSize: 12,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
