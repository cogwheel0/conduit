import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

/// On the node's own answer to a plain http request that did not get to its
/// server (native/tailscale/not_allowed.go), and what it says where the server's
/// device turned the request away. The node takes a server's own off; out of a
/// tunnel, it can only be the server's.
const _notReachedHeader = 'conduit-tailscale-not-reached';
const _notAllowed = 'not-allowed';

/// The latter for a tunnel, of which `dart:io` tells only this.
const _tunnelNotAllowed = 'Tailscale Not Allowed';

/// The addresses whose device last turned this one away: what a screen says of
/// them, and what waits for them. No request is refused by it: each one asks
/// anew, and one that gets through takes its address off.
final class TailscaleNotAllowed {
  TailscaleNotAllowed(this._onChanged);

  final void Function() _onChanged;
  final Set<String> _origins = {};

  /// By [tailscaleOriginKey]: the access rules can let one port through and
  /// not another.
  Set<String> get origins => Set.of(_origins);

  bool names(Uri uri) => _origins.contains(tailscaleOriginKey(uri));

  void turnedAway(Uri uri) {
    if (_origins.add(tailscaleOriginKey(uri))) _onChanged();
  }

  void gotThrough(Uri uri) {
    if (_origins.remove(tailscaleOriginKey(uri))) _onChanged();
  }

  void clear() => _origins.clear();

  /// The request to [url] that [open] opens through the node. It fails with a
  /// refusal when the device there turned it away.
  Future<HttpClientRequest> open(
    Uri url,
    Future<HttpClientRequest> Function() open,
  ) async {
    Never fail(Uri at) {
      turnedAway(at);
      throw witnessed(
        TailscaleRouteRefused(TailscaleRefusalReason.notAllowed, uri: at),
      );
    }

    final HttpClientRequest request;
    try {
      request = await open();
    } on HttpException catch (error) {
      if (error.message.contains(_tunnelNotAllowed)) fail(url);
      rethrow;
    }
    return _TellingRequest(request, (response) async {
      // Where it was sent on to, which only an answer of its server does.
      final at = response.redirects.fold(
        url,
        (from, redirect) => from.resolveUri(redirect.location),
      );
      if (response.redirects.isNotEmpty) gotThrough(url);
      final notReached = at.isScheme('https')
          ? null
          : response.headers.value(_notReachedHeader);
      if (notReached == null) gotThrough(at);
      if (notReached != _notAllowed) return response;
      await response.drain<void>();
      fail(at);
    });
  }
}

final class _TellingRequest implements HttpClientRequest {
  _TellingRequest(this._inner, this._tell);

  final HttpClientRequest _inner;
  final Future<HttpClientResponse> Function(HttpClientResponse response) _tell;
  Future<HttpClientResponse>? _told;

  Future<HttpClientResponse> _answer(HttpClientResponse response) =>
      _told ??= _tell(response);

  @override
  Future<HttpClientResponse> close() => _inner.close().then(_answer);
  @override
  Future<HttpClientResponse> get done => _inner.done.then(_answer);

  @override
  bool get bufferOutput => _inner.bufferOutput;
  @override
  set bufferOutput(bool value) => _inner.bufferOutput = value;
  @override
  int get contentLength => _inner.contentLength;
  @override
  set contentLength(int value) => _inner.contentLength = value;
  @override
  Encoding get encoding => _inner.encoding;
  @override
  set encoding(Encoding value) => _inner.encoding = value;
  @override
  bool get followRedirects => _inner.followRedirects;
  @override
  set followRedirects(bool value) => _inner.followRedirects = value;
  @override
  int get maxRedirects => _inner.maxRedirects;
  @override
  set maxRedirects(int value) => _inner.maxRedirects = value;
  @override
  bool get persistentConnection => _inner.persistentConnection;
  @override
  set persistentConnection(bool value) => _inner.persistentConnection = value;
  @override
  HttpConnectionInfo? get connectionInfo => _inner.connectionInfo;
  @override
  List<Cookie> get cookies => _inner.cookies;
  @override
  HttpHeaders get headers => _inner.headers;
  @override
  String get method => _inner.method;
  @override
  Uri get uri => _inner.uri;
  @override
  void abort([Object? exception, StackTrace? stackTrace]) =>
      _inner.abort(exception, stackTrace);
  @override
  void add(List<int> data) => _inner.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _inner.addStream(stream);
  @override
  Future<void> flush() => _inner.flush();
  @override
  void write(Object? object) => _inner.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _inner.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _inner.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _inner.writeln(object);
}
