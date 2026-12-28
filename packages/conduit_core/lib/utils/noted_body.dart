import 'dart:convert';

import 'package:dio/dio.dart';

const _hadBody = 'answerHadBody';

/// A [Options.responseDecoder] that decodes as Dio does, and notes for
/// [answeredNull] whether there was a body.
String notingItsBody(
  List<int> bytes,
  RequestOptions options,
  ResponseBody body,
) {
  options.extra[_hadBody] = bytes.isNotEmpty;
  return utf8.decode(bytes, allowMalformed: true);
}

/// Whether [response], asked for with [notingItsBody], is JSON's `null`. Dio
/// gives null for an empty body too, which may be a proxy's.
bool answeredNull(Response<dynamic> response) =>
    response.data == null && response.requestOptions.extra[_hadBody] == true;
