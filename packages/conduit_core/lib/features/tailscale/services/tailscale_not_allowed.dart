import 'dart:async';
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

  /// The request that [open] opens, wherever it goes. It fails with a refusal
  /// where the device at its last address turned it away.
  Future<HttpClientRequest> open(
    Future<HttpClientRequest> Function() open,
  ) async {
    final hops = RequestHops._();
    final HttpClientRequest request;
    try {
      request = await runZoned(open, zoneValues: {_hopsKey: hops});
    } on HttpException catch (error) {
      _failed(hops, error);
      rethrow;
    }
    return _TellingRequest(
      request,
      (response) => _answered(hops, response),
      (error) => _failed(hops, error),
    );
  }

  Future<HttpClientResponse> _answered(
    RequestHops hops,
    HttpClientResponse response,
  ) async {
    _sentOn(hops);
    final last = hops._last;
    // Off the node, the header is whatever the server there says.
    if (last == null || !last.throughNode) return response;
    final notReached = last.url.isScheme('https')
        ? null
        : response.headers.value(_notReachedHeader);
    if (notReached == null) gotThrough(last.url);
    if (notReached != _notAllowed) return response;
    await response.drain<void>();
    _refuse(last.url);
  }

  void _failed(RequestHops hops, Object error) {
    _sentOn(hops);
    final last = hops._last;
    if (last == null || !last.throughNode) return;
    // The server's own answer, which led nowhere.
    if (error is RedirectException) gotThrough(last.url);
    if (error is HttpException && error.message.contains(_tunnelNotAllowed)) {
      _refuse(last.url);
    }
  }

  /// Each address but the last answered: that it is somewhere else.
  void _sentOn(RequestHops hops) {
    final last = hops._last;
    if (last == null) return;
    final end = tailscaleOriginKey(last.url);
    for (final hop in hops._all) {
      // The last one is asked twice where the node wants its password first.
      if (hop.throughNode && tailscaleOriginKey(hop.url) != end) {
        gotThrough(hop.url);
      }
    }
  }

  Never _refuse(Uri url) {
    turnedAway(url);
    throw witnessed(
      TailscaleRouteRefused(TailscaleRefusalReason.notAllowed, uri: url),
    );
  }
}

final Object _hopsKey = Object();

/// The addresses a request went to, one after the other. `dart:io` follows a
/// redirect by itself, and asks the client's proxy rule about each address:
/// that is where they are noted, in the zone the request was opened in.
final class RequestHops {
  RequestHops._();

  /// [rule], a client's, which notes where it is asked about. [carries] says
  /// whether what it answers leads through the node.
  static String Function(Uri url) noting(
    String Function(Uri url) rule,
    bool Function(String route) carries,
  ) => (asked) {
    // A tunnel the node wants its password for is asked for again by its host
    // and port alone.
    final url = asked.hasScheme ? asked : asked.replace(scheme: 'https');
    final route = rule(url);
    final hops = Zone.current[_hopsKey] as RequestHops?;
    hops?._all.add((url: url, throughNode: carries(route)));
    return route;
  };

  final List<({Uri url, bool throughNode})> _all = [];

  ({Uri url, bool throughNode})? get _last => _all.lastOrNull;
}

final class _TellingRequest implements HttpClientRequest {
  _TellingRequest(this._inner, this._tell, this._failed);

  final HttpClientRequest _inner;
  final Future<HttpClientResponse> Function(HttpClientResponse response) _tell;

  /// Throws in place of the error, or returns.
  final void Function(Object error) _failed;
  Future<HttpClientResponse>? _told;

  Future<HttpClientResponse> _answer(Future<HttpClientResponse> answer) =>
      answer.then(
        (response) => _told ??= _tell(response),
        onError: (Object error, StackTrace stack) {
          _failed(error);
          Error.throwWithStackTrace(error, stack);
        },
      );

  @override
  Future<HttpClientResponse> close() => _answer(_inner.close());
  @override
  Future<HttpClientResponse> get done => _answer(_inner.done);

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
