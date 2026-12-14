import 'dart:convert';

import 'package:dio/dio.dart';

/// Answers every request with a note the account may edit, recording which
/// bearer token each one carried.
class RecordingNoteAdapter implements HttpClientAdapter {
  final authorizations = <String>[];

  /// What the server currently says about the note; defaults to a writable
  /// one for [shared-1].
  Map<String, dynamic>? body;

  /// When set, a response waits for it, so a test can change account while a
  /// request is in flight.
  Future<void>? hold;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    authorizations.add('${options.headers['Authorization']}');
    final gate = hold;
    if (gate != null) await gate;
    return ResponseBody.fromString(
      jsonEncode(
        body ??
            {
              'id': 'shared-1',
              'user_id': 'creator-9',
              'write_access': true,
              'access_grants': <Map<String, dynamic>>[],
            },
      ),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
