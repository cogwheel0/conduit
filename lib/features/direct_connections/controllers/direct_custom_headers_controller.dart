import 'dart:collection';

import 'package:flutter/widgets.dart';

import 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';
import 'package:conduit_core/network/form_headers.dart';

export 'package:conduit_core/features/direct_connections/models/direct_custom_header.dart';

enum DirectCustomHeadersChange { input, collection }

/// Owns custom-header input, validation, and collection mutations.
final class DirectCustomHeadersController {
  DirectCustomHeadersController({
    required this.onChanged,
    required this.apiKeyHeader,
    required this.anotherServer,
  }) {
    name.addListener(_handleInputChanged);
    value.addListener(_handleInputChanged);
  }

  final ValueChanged<DirectCustomHeadersChange> onChanged;
  final bool Function() apiKeyHeader;
  final bool Function() anotherServer;
  final name = TextEditingController();
  final value = TextEditingController();
  final valueFocusNode = FocusNode();
  FormHeaders _headers = FormHeaders();

  DirectHeaderValidationError? _error;
  bool _updatingInput = false;

  /// The headers that go to the address typed.
  UnmodifiableMapView<String, String> get headers =>
      UnmodifiableMapView(_headers.toSend(anotherServer: anotherServer()));

  /// The saved ones that don't.
  List<String> get notSent => _headers.notSent(anotherServer: anotherServer());
  DirectHeaderValidationError? get error => _error;
  bool get canAdd => name.text.trim().isNotEmpty;

  void hydrate(Map<String, String> headers) {
    _headers = FormHeaders(headers);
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
    final validationError = validateDirectCustomHeader(
      headers.keys,
      name: normalizedName,
      apiKeyHeader: apiKeyHeader(),
      value: value.text,
    );
    if (validationError != null) {
      _error = validationError;
      onChanged(DirectCustomHeadersChange.input);
      return false;
    }
    _headers.add(normalizedName, value.text, anotherServer: anotherServer());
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
    if (!headers.containsKey(name)) return;
    _headers.remove(name, anotherServer: anotherServer());
    _markChanged();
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
