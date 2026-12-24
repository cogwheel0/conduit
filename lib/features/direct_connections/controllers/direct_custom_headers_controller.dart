import 'dart:collection';

import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';
import 'package:conduit_core/network/edited_headers.dart';

export 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';

enum DirectCustomHeadersChange { input, collection }

/// Owns custom-header input, validation, and collection mutations.
final class DirectCustomHeadersController {
  DirectCustomHeadersController({
    required this.onChanged,
    required this.apiKeyHeader,
    required this.serverChanged,
  }) {
    name.addListener(_handleInputChanged);
    value.addListener(_handleInputChanged);
  }

  final ValueChanged<DirectCustomHeadersChange> onChanged;
  final bool Function() apiKeyHeader;

  /// Whether the address typed is another server's than the saved one's.
  final bool Function() serverChanged;
  final name = TextEditingController();
  final value = TextEditingController();
  final valueFocusNode = FocusNode();
  EditedHeaders _edited = const EditedHeaders();

  DirectHeaderValidationError? _error;
  bool _updatingInput = false;

  EditedHeaders get edited => _edited;

  /// The headers to send to the address typed.
  Map<String, String> get headers =>
      UnmodifiableMapView(_edited.toSend(another: serverChanged()));

  /// The saved headers that ask for a value of their own for it.
  List<String> get asking => _edited.asking(another: serverChanged());
  DirectHeaderValidationError? get error => _error;
  bool get canAdd => name.text.trim().isNotEmpty;

  void hydrate(Map<String, String> headers) {
    _edited = EditedHeaders.saved(headers);
    _error = null;
  }

  void _handleInputChanged() {
    if (_updatingInput) return;
    _error = null;
    onChanged(DirectCustomHeadersChange.input);
  }

  void clearError() {
    _error = null;
  }

  bool commitPending() {
    final hasName = name.text.trim().isNotEmpty;
    final hasValue = value.text.isNotEmpty;
    if (!hasName && !hasValue) return true;
    if (!hasName) {
      _error = const DirectHeaderValidationError(
        DirectHeaderValidationIssue.nameRequired,
      );
      onChanged(DirectCustomHeadersChange.input);
      return false;
    }
    return add();
  }

  bool add() {
    if (!canAdd) return false;
    final normalizedName = name.text.trim();
    // One that asks for its value takes this one.
    final asked = asking;
    final validationError = validateDirectCustomHeader(
      _edited.rows.keys.where((listed) => !asked.contains(listed)),
      name: normalizedName,
      apiKeyHeader: apiKeyHeader(),
      value: value.text,
    );
    if (validationError != null) {
      _error = validationError;
      onChanged(DirectCustomHeadersChange.input);
      return false;
    }
    _edited = _edited.withValue(
      normalizedName,
      value.text,
      another: serverChanged(),
    );
    _updatingInput = true;
    try {
      name.clear();
      value.clear();
    } finally {
      _updatingInput = false;
    }
    _markChanged();
    return true;
  }

  void remove(String name) {
    if (_edited.nameOf(name) == null) return;
    _edited = _edited.without(name);
    _markChanged();
  }

  /// Gives the saved header [name] a value for another server; an empty one
  /// lets it ask again.
  void answer(String name, String value) {
    if (!serverChanged() || _edited.rows[name]?.saved == null) return;
    _edited = _edited.withValue(name, value, another: serverChanged());
    _error = value.isEmpty || isValidDirectHeaderValue(value)
        ? null
        : const DirectHeaderValidationError(
            DirectHeaderValidationIssue.invalidValue,
          );
    onChanged(DirectCustomHeadersChange.collection);
  }

  void _markChanged() {
    _error = null;
    onChanged(DirectCustomHeadersChange.collection);
  }

  void dispose() {
    name.removeListener(_handleInputChanged);
    value.removeListener(_handleInputChanged);
    name.dispose();
    value.dispose();
    valueFocusNode.dispose();
  }
}
