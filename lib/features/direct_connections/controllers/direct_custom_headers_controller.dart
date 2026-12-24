import 'dart:collection';

import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';
import 'package:conduit_core/network/edited_secrets.dart';

export 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';

enum DirectCustomHeadersChange { input, collection }

/// Owns custom-header input, validation, and collection mutations.
final class DirectCustomHeadersController {
  DirectCustomHeadersController({
    required this.onChanged,
    required this.apiKeyHeader,
    required this.secrets,
  }) {
    name.addListener(_handleInputChanged);
    value.addListener(_handleInputChanged);
  }

  final ValueChanged<DirectCustomHeadersChange> onChanged;
  final bool Function() apiKeyHeader;

  /// The secrets of the form these headers are in.
  final EditedSecrets Function() secrets;
  final name = TextEditingController();
  final value = TextEditingController();
  final valueFocusNode = FocusNode();

  DirectHeaderValidationError? _error;
  bool _updatingInput = false;

  /// The headers as the form lists them for the address typed.
  Map<String, EditedHeader> get rows => secrets().headers;

  /// The headers to send there.
  Map<String, String> get headers => UnmodifiableMapView(secrets().toSend);
  DirectHeaderValidationError? get error => _error;
  bool get canAdd => name.text.trim().isNotEmpty;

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
    final validationError = validateDirectCustomHeader(
      rows.keys,
      name: normalizedName,
      apiKeyHeader: apiKeyHeader(),
      value: value.text,
    );
    if (validationError != null) {
      _error = validationError;
      onChanged(DirectCustomHeadersChange.input);
      return false;
    }
    secrets().type(normalizedName, value.text);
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
    if (!rows.containsKey(name)) return;
    secrets().type(name, null);
    _markChanged();
  }

  /// Gives the header [name] its value for this server. One that a header
  /// cannot carry is not kept: the header asks again.
  void answer(String name, String value) {
    if (rows[name]?.asked != true) return;
    final valid = isValidDirectHeaderValue(value);
    secrets().type(name, valid ? value : '');
    _markChanged(
      valid
          ? null
          : DirectHeaderValidationError(
              DirectHeaderValidationIssue.invalidValue,
              headerName: name,
            ),
    );
  }

  void _markChanged([DirectHeaderValidationError? error]) {
    _error = error;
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
