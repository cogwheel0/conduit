import 'dart:async';
import 'dart:convert';
import 'dart:io';

typedef InMemoryAnswer = ({int status, String type, String body});

/// Answers every request of the app's HTTP clients in memory
/// (`HttpOverrides.global`), so nothing waits on a network.
abstract class InMemoryHttp extends HttpOverrides {
  Future<InMemoryAnswer> answer(Uri url, HttpHeaders headers);

  /// Where [url] redirects to, when it does.
  String? redirectOf(Uri url) => null;

  @override
  HttpClient createHttpClient(SecurityContext? context) => _Client(this);
}

final class _Client implements HttpClient {
  _Client(this.http);

  final InMemoryHttp http;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _Request(http, url);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Request implements HttpClientRequest {
  _Request(this.http, this.url);

  final InMemoryHttp http;
  final Uri url;

  @override
  final HttpHeaders headers = _Headers();

  @override
  Future<HttpClientResponse> close() async =>
      _Response(await http.answer(url, headers), http.redirectOf(url));

  @override
  Future<void> addStream(Stream<List<int>> stream) => stream.drain<void>();

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Response extends Stream<List<int>> implements HttpClientResponse {
  _Response(this.answer, this.location);

  final InMemoryAnswer answer;
  final String? location;

  @override
  int get statusCode => location == null ? answer.status : 301;

  @override
  String get reasonPhrase => 'OK';

  @override
  bool get isRedirect => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  X509Certificate? get certificate => null;

  @override
  HttpHeaders get headers {
    final headers = _Headers()..set(HttpHeaders.contentTypeHeader, answer.type);
    if (location case final to?) headers.set(HttpHeaders.locationHeader, to);
    return headers;
  }

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    // Cancelled with a future of this zone: a plain stream's is the root
    // zone's, which fake time never completes.
    final body = StreamController<List<int>>(onCancel: () async {})
      ..add(utf8.encode(answer.body));
    unawaited(body.close());
    return body.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

final class _Headers implements HttpHeaders {
  final _values = <String, List<String>>{};

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) =>
      _values[name.toLowerCase()] = ['$value'];

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) =>
      (_values[name.toLowerCase()] ??= []).add('$value');

  @override
  String? value(String name) => _values[name.toLowerCase()]?.join(', ');

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];

  @override
  void forEach(void Function(String name, List<String> values) action) =>
      _values.forEach(action);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
