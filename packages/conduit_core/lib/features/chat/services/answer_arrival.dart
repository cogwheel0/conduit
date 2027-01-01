import 'package:dio/dio.dart';

import 'package:conduit_core/auth/openwebui_account_security.dart'
    show OpenWebUiChangeOutcome, openWebUiChangeOutcome;
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesDecisionAnswerUncertain;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/network/unanswered.dart';

/// Whether the answer to a question or an approval may have reached its server,
/// though sending it ended with [error].
bool answerMayHaveArrived(Object error) => switch (error) {
  HermesDecisionAnswerUncertain() => true,
  DioException() => openWebUiChangeMayBeMade(error),
  LibreChatApiException(:final statusCode?) =>
    openWebUiChangeOutcome(statusCode) == OpenWebUiChangeOutcome.unknown,
  LibreChatApiException(:final unanswered) =>
    unanswered == UnansweredRequest.mayHaveArrived,
  _ => false,
};

/// The server has settled the question, by an answer or as it expired: the one
/// just sent changed nothing.
final class PromptAlreadySettled implements Exception {
  const PromptAlreadySettled();

  @override
  String toString() => 'The server already settled this prompt.';
}
