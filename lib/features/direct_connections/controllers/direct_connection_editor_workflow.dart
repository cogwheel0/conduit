import 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_workflow.dart';
import 'package:flutter/foundation.dart';

import 'direct_connection_editor_form.dart';

export 'package:conduit_core/features/direct_connections/controllers/direct_connection_editor_workflow.dart';

final class DirectConnectionEditorWorkflow
    extends DirectEditorSession<DirectConnectionEditorForm>
    with ChangeNotifier {
  DirectConnectionEditorWorkflow({
    required super.gateway,
    String? defaultConnectionName,
  }) : super(
         form: defaultConnectionName == null
             ? DirectConnectionEditorForm(mode: gateway.mode)
             : DirectConnectionEditorForm(
                 mode: gateway.mode,
                 defaultName: defaultConnectionName,
               ),
       );

  @override
  void dispose() {
    close();
    form.dispose();
    super.dispose();
  }
}
