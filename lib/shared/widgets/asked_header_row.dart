import 'package:flutter/widgets.dart';

import '../../l10n/app_localizations.dart';
import 'conduit_components.dart';

/// A saved header of a connection that moves to another server: its value
/// for that one is typed here, or the header is removed.
class AskedHeaderRow extends StatefulWidget {
  const AskedHeaderRow({
    super.key,
    required this.name,
    required this.typed,
    required this.onTyped,
    required this.remove,
    this.iosSettingsRow = false,
  });

  final String name;
  final String typed;

  /// Takes the value typed; what is wrong with it, or null.
  final String? Function(String value) onTyped;

  /// The button that removes the header.
  final Widget remove;
  final bool iosSettingsRow;

  @override
  State<AskedHeaderRow> createState() => _AskedHeaderRowState();
}

class _AskedHeaderRowState extends State<AskedHeaderRow> {
  late final _value = TextEditingController(text: widget.typed);
  String? _error;

  @override
  void didUpdateWidget(AskedHeaderRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Given elsewhere on the page, or another server's now.
    if (widget.typed != oldWidget.typed && widget.typed != _value.text) {
      _value.text = widget.typed;
      _error = null;
    }
  }

  @override
  void dispose() {
    _value.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AccessibleFormField(
      label: widget.name,
      hint: l10n.headerValue,
      controller: _value,
      obscureText: true,
      autocorrect: false,
      isRequired: true,
      errorText: _error,
      iosSettingsRow: widget.iosSettingsRow,
      onChanged: (value) => setState(() => _error = widget.onTyped(value)),
      suffixIcon: widget.remove,
    );
  }
}
