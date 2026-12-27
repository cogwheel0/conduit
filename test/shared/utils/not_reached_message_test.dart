import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/shared/utils/not_reached_message.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/models/answer_failure.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a server not reached is told from one that refused, on Open WebUI and '
      'on LibreChat', () {
    final l10n = AppLocalizationsEn();
    for (final (error, notReached) in <(Object?, bool)>[
      (const OpenWebUiNotConnectedException(), true),
      (
        const LibreChatApiException(
          message: 'away',
          reason: AnswerErrorCode.unreachable,
        ),
        true,
      ),
      (const LibreChatApiException(message: 'no', statusCode: 403), false),
      (null, false),
    ]) {
      expect(
        failedOrNotReached(l10n, error, 'Failed'),
        notReached ? l10n.unableToConnectServer : 'Failed',
        reason: '$error',
      );
    }
  });
}
