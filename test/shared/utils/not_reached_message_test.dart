import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/features/chat/widgets/chat_branch_actions.dart';
import 'package:conduit/shared/utils/not_reached_message.dart';
import 'package:conduit/shared/utils/server_said_text.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart';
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

  test('a refused action on a chat says what the server said, and no reason '
      'of the app\'s own stands beside it', () {
    final l10n = AppLocalizationsEn();
    const said = (name: 'Harbour', words: 'No copies here.');
    final words = l10n.answerErrorServerSays(said.name, said.words);
    for (final (error, told) in <(Object?, String)>[
      (null, 'Failed.'),
      (const OpenWebUiNotConnectedException(), l10n.unableToConnectServer),
      (const ChatBranchException(ChatBranchFailure.forkFailed), 'Failed.'),
      (
        const ChatBranchException(ChatBranchFailure.forkFailed, said: said),
        'Failed.\n$words',
      ),
      (
        const ChatBranchException(
          ChatBranchFailure.forkFailed,
          notReached: true,
        ),
        l10n.unableToConnectServer,
      ),
    ]) {
      expect(chatActionFailed(l10n, error, 'Failed.'), told, reason: '$error');
    }
    expect(
      chatBranchFailureMessage(
        l10n,
        const ChatBranchException(ChatBranchFailure.forkFailed, said: said),
      ),
      '${l10n.chatForkFailed}\n$words',
    );
  });

  test('a copy of a shared chat that failed is never told as a branch', () {
    final l10n = AppLocalizationsEn();
    for (final (reason, told) in [
      (ChatBranchFailure.forkForbidden, l10n.chatDuplicateForbidden),
      (ChatBranchFailure.forkFailed, l10n.hermesContinueInCopyFailed),
      (ChatBranchFailure.forkUnsupported, l10n.hermesContinueInCopyFailed),
      (ChatBranchFailure.unavailable, l10n.hermesContinueInCopyFailed),
      (ChatBranchFailure.offline, l10n.unableToConnectServer),
      (ChatBranchFailure.forkSourceMissing, l10n.chatForkSourceMissing),
    ]) {
      expect(
        sharedChatCopyFailureMessage(l10n, ChatBranchException(reason)),
        told,
      );
    }
  });
}
