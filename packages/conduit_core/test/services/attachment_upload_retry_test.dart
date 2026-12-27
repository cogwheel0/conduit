import 'dart:io';
import 'dart:math';

import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/services/attachment_upload_retry.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

DioException _dio(DioExceptionType type, {Object? error}) => DioException(
  requestOptions: RequestOptions(path: '/api/v1/files/'),
  type: type,
  error: error,
);

void main() {
  test('no connection waits for the network; a request that may have '
      'arrived is the user\'s to retry; a refusal is tried again', () {
    expect(
      classifyUploadFailure(_dio(DioExceptionType.connectionError)),
      UploadFailureKind.offline,
    );
    expect(
      classifyUploadFailure(
        _dio(DioExceptionType.unknown, error: const HandshakeException()),
      ),
      UploadFailureKind.offline,
    );
    // One met while connecting is a connectionError: this one came later.
    expect(
      classifyUploadFailure(
        _dio(DioExceptionType.unknown, error: const SocketException('reset')),
      ),
      UploadFailureKind.indeterminate,
    );
    expect(
      classifyUploadFailure(_dio(DioExceptionType.sendTimeout)),
      UploadFailureKind.indeterminate,
    );
    expect(
      classifyUploadFailure(const SocketException('reset')),
      UploadFailureKind.indeterminate,
    );
    expect(
      classifyUploadFailure(_dio(DioExceptionType.badResponse)),
      UploadFailureKind.retryable,
    );
    expect(classifyUploadFailure(StateError('x')), UploadFailureKind.retryable);
    final sentOn = RequestOptions(path: 'http://chat.example/api/v1/files/');
    expect(
      classifyUploadFailure(
        DioException.badResponse(
          statusCode: 301,
          requestOptions: sentOn,
          response: Response<void>(
            requestOptions: sentOn,
            statusCode: 301,
            headers: Headers.fromMap({
              'location': ['https://chat.example/api/v1/files/'],
            }),
          ),
        ),
      ),
      UploadFailureKind.needsHttps,
    );
  });

  test('the wait doubles from five seconds up to five minutes', () {
    final none = _NoJitter();
    expect(uploadRetryDelay(1, random: none), const Duration(seconds: 5));
    expect(uploadRetryDelay(2, random: none), const Duration(seconds: 10));
    expect(uploadRetryDelay(3, random: none), const Duration(seconds: 20));
    expect(uploadRetryDelay(20, random: none), const Duration(minutes: 5));
    expect(kUploadMaxRetries, 4);
  });

  test('a refusal for good is told from one that can pass', () {
    DioException answered(int status, [Object? data]) =>
        DioException.badResponse(
          statusCode: status,
          requestOptions: RequestOptions(),
          response: Response<Object?>(
            requestOptions: RequestOptions(),
            statusCode: status,
            data: data,
          ),
        );
    // A sign-in proxy's, once its own session is over.
    const page = '<html><title>403 Forbidden</title></html>';
    LibreChatApiException libreChat(int status, Object data) =>
        LibreChatApiException.fromResponse(answered(status, data).response);
    const own = {'message': 'Forbidden: Insufficient permissions'};
    for (final (error, forGood) in <(Object, bool)>[
      (answered(413), true),
      (answered(413, page), true),
      (answered(415, {'detail': 'no'}), true),
      (answered(415, page), false),
      (answered(403, {'detail': 'no'}), true),
      (answered(403, page), false),
      (answered(403), false),
      // The words of Open WebUI's files.py.
      (answered(400, {'detail': 'File type exe is not allowed'}), true),
      (answered(400, {'detail': 'No space left on device'}), false),
      (answered(400), false),
      (answered(401), false),
      (answered(429), false),
      (answered(500), false),
      (const LibreChatApiException(message: 'no', statusCode: 413), true),
      (libreChat(413, page), true),
      (libreChat(415, own), true),
      (libreChat(415, page), false),
      (libreChat(403, own), true),
      (
        libreChat(403, {
          'error': 'Forbidden',
          'message': 'Insufficient permissions to upload files to this agent',
        }),
        true,
      ),
      (libreChat(403, page), false),
      // A sign-in proxy that answers in JSON, too.
      (libreChat(403, {'error': 'authentication required'}), false),
      (libreChat(403, {'message': 'Forbidden'}), false),
      // A ban ends.
      (libreChat(403, {'message': LibreChatApiException.bannedMessage}), false),
      (const LibreChatApiException(message: 'no', statusCode: 500), false),
      (const LibreChatApiException(message: 'no'), false),
      (const SocketException('gone'), false),
    ]) {
      expect(refusedForGood(error), forGood, reason: '$error');
    }
  });

  test('the server\'s own reason is one short line, and a proxy has none', () {
    DioException openWebUi(Object data) => DioException.badResponse(
      statusCode: 500,
      requestOptions: RequestOptions(),
      response: Response<Object>(
        requestOptions: RequestOptions(),
        statusCode: 500,
        data: data,
      ),
    );
    LibreChatApiException libreChat(Object data) =>
        LibreChatApiException.fromResponse(
          openWebUi(data).response,
          sent: ['tide-secret'],
        );
    const page = '<html><title>502 Bad Gateway</title></html>';
    for (final (error, reason) in <(Object, String?)>[
      (openWebUi({'detail': 'Disk\n full '}), 'Disk full'),
      (openWebUi({'detail': 'x' * 200}), '${'x' * 89}…'),
      (openWebUi({'detail': page}), null),
      (openWebUi(page), null),
      (libreChat({'message': 'Disk full'}), 'Disk full'),
      (libreChat(page), null),
      (const SocketException('gone'), null),
    ]) {
      expect(uploadServerReason(error), reason, reason: '$error');
    }
    expect(
      uploadServerReason(libreChat({'message': 'Bad token tide-secret'})),
      isNot(contains('tide-secret')),
    );
  });
}

class _NoJitter implements Random {
  @override
  int nextInt(int max) => 0;

  @override
  bool nextBool() => false;

  @override
  double nextDouble() => 0;
}
