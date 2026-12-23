import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

const _account = 'account-1';
const _settings = <String, dynamic>{
  'ui': {'system': 'Answer briefly.'},
};
const _newer = <String, dynamic>{
  'ui': {'system': 'Answer at length.'},
};

DioException _error(DioExceptionType type, [int? status, String? page]) {
  final request = RequestOptions(path: '/api/v1/users/user/settings');
  return DioException(
    requestOptions: request,
    type: type,
    response: status == null
        ? null
        : Response(
            requestOptions: request,
            statusCode: status,
            headers: Headers.fromMap({
              Headers.contentTypeHeader: [page ?? 'application/json'],
            }),
          ),
  );
}

DioException _refused(int status, [String? page]) =>
    _error(DioExceptionType.badResponse, status, page);

/// A server that answers the reads in turn, and hangs after [answers].
class _Server {
  _Server([this.answers = const []]);

  final List<Object> answers;
  final hanging = <Completer<Map<String, dynamic>>>[];
  int reads = 0;

  Future<Map<String, dynamic>> read() async {
    if (reads < answers.length) {
      final answer = answers[reads++];
      if (answer is Map<String, dynamic>) return answer;
      throw answer;
    }
    reads++;
    hanging.add(Completer());
    return hanging.last.future;
  }
}

void main() {
  /// Runs [body] on simulated time. [turn] asks for the settings and answers
  /// what it got and after how many seconds, null while it waits.
  void onTime(
    String what,
    _Server Function() makeServer,
    void Function(
      FakeAsync time,
      _Server server,
      OpenWebUiUserSettingsCache cache,
      ({Map<String, dynamic>? settings, int seconds})? Function() Function({
        String owner,
        bool fresh,
        bool brief,
      })
      turn,
    )
    body,
  ) => test(what, () {
    fakeAsync((time) {
      final server = makeServer();
      final cache = OpenWebUiUserSettingsCache();
      body(time, server, cache, ({
        owner = _account,
        fresh = false,
        brief = false,
      }) {
        final asked = time.elapsed;
        ({Map<String, dynamic>? settings, int seconds})? got;
        cache
            .read(
              owner,
              first: server.read,
              again: server.read,
              current: () => true,
              fresh: fresh,
              brief: brief,
            )
            .then(
              (settings) => got = (
                settings: settings,
                seconds: (time.elapsed - asked).inSeconds,
              ),
            );
        time.flushMicrotasks();
        return () => got;
      });
    });
  });

  group('a server that hangs', () {
    onTime('is waited for 3 seconds with a copy, and by no later turn',
        _Server.new, (time, server, cache, turn) {
      cache.remember(_account, _settings);
      final first = turn();
      time.elapse(const Duration(milliseconds: 2900));
      check(first()).isNull();
      time.elapse(const Duration(milliseconds: 200));
      check(first()).equals((settings: _settings, seconds: 3));

      check(turn()()).equals((settings: _settings, seconds: 0));
      check(server.reads).equals(1);
    });

    onTime('is waited for 10 seconds without a copy, by all turns together',
        _Server.new, (time, server, cache, turn) {
      final first = turn();
      time.elapse(const Duration(seconds: 4));
      final second = turn();
      time.elapse(const Duration(seconds: 6));
      check(first()).equals((settings: null, seconds: 10));
      check(second()).equals((settings: null, seconds: 6));
      check(server.reads).equals(1);
    });

    onTime('is waited for 10 seconds by a turn that takes no copy',
        _Server.new, (time, server, cache, turn) {
      cache.remember(_account, _settings);
      final got = turn(fresh: true);
      time.elapse(const Duration(seconds: 10));
      check(got()).equals((settings: null, seconds: 10));
    });

    onTime('holds up a message being stored for 3 seconds', _Server.new,
        (time, server, cache, turn) {
      final got = turn(brief: true);
      time.elapse(const Duration(seconds: 3));
      check(got()).equals((settings: null, seconds: 3));
      // The one that sends it waits on the same read.
      final sending = turn();
      time.elapse(const Duration(seconds: 7));
      check(sending()).equals((settings: null, seconds: 7));
      check(server.reads).equals(1);
    });

    onTime('is not asked again as its time runs out', _Server.new,
        (time, server, cache, turn) {
      turn();
      time.elapse(const Duration(seconds: 30));
      server.hanging.single.completeError(
        _error(DioExceptionType.receiveTimeout),
      );
      time.elapse(const Duration(seconds: 1));
      check(server.reads).equals(1);
    });

    // Retry after a refusal, while the request that hung is still open.
    onTime('is asked again by the turn after a refusal, with 10 seconds of '
        'its own', _Server.new, (time, server, cache, turn) {
      final refused = turn();
      time.elapse(const Duration(seconds: 10));
      check(refused()).equals((settings: null, seconds: 10));

      final again = turn();
      check(server.reads).equals(2);
      time.elapse(const Duration(seconds: 9));
      check(again()).isNull();
      server.hanging.last.complete(_settings);
      time.flushMicrotasks();
      check(again()).equals((settings: _settings, seconds: 9));
    });

    onTime('is asked again for a message sent anew once it is slow, unless '
        'there is a copy', _Server.new, (time, server, cache, turn) {
      turn(brief: true);
      time.elapse(const Duration(seconds: 4));
      final anew = turn(brief: true);
      check(server.reads).equals(2);
      time.elapse(const Duration(seconds: 3));
      check(anew()).equals((settings: null, seconds: 3));

      cache.remember(_account, _settings);
      check(turn(brief: true)()).equals((settings: _settings, seconds: 0));
      check(server.reads).equals(2);
    });

    onTime('still gives the copy when it answers late', _Server.new,
        (time, server, cache, turn) {
      turn();
      time.elapse(const Duration(seconds: 20));
      server.hanging.single.complete(_settings);
      time.flushMicrotasks();
      check(cache.copyFor(_account)).equals(_settings);
    });
  });

  // What counts as an answer. Where there is one, the turn goes out.
  for (final (what, error, settings, reads) in [
    ('404 in JSON: no such settings', _refused(404), const {}, 1),
    ('405: no such settings', _refused(405, 'text/plain'), const {}, 1),
    ('404 as a page: a proxy', _refused(404, 'text/html; charset=utf-8'), null, 2),
    ('200 as a page: a proxy', _refused(200, 'text/html'), null, 2),
    ('401', _refused(401), null, 2),
    ('500', _refused(500), null, 2),
    ('502', _refused(502), null, 2),
    ('503', _refused(503), null, 2),
    ('a dropped connection', _error(DioExceptionType.connectionError), null, 2),
    ('no connection in time', _error(DioExceptionType.connectionTimeout), null, 1),
    ('no answer in time', _error(DioExceptionType.receiveTimeout), null, 1),
  ]) {
    onTime('$what ${settings == null ? 'is no answer' : 'is an answer'}',
        () => _Server([error, error]), (time, server, cache, turn) {
      final got = turn();
      check(got()).isNotNull();
      check(got()!.settings?.isEmpty).equals(settings?.isEmpty);
      check(server.reads).equals(reads);
    });
  }

  onTime('an error that comes at once is tried once more',
      () => _Server([_refused(502), _settings]), (time, server, cache, turn) {
    check(turn()()).equals((settings: _settings, seconds: 0));
  });

  group('the copy', () {
    onTime('counts for an hour, for its account only', _Server.new,
        (time, server, cache, turn) {
      cache.remember(_account, _settings);
      check(cache.copyFor('account-2')).isNull();
      time.elapse(const Duration(minutes: 60));
      check(cache.copyFor(_account)).equals(_settings);
      time.elapse(const Duration(seconds: 1));
      check(cache.copyFor(_account)).isNull();
    });

    onTime('is not given to another account, nor its read', _Server.new,
        (time, server, cache, turn) {
      cache.remember(_account, _settings);
      turn();
      final other = turn(owner: 'account-2');
      check(server.reads).equals(2);
      time.elapse(const Duration(seconds: 10));
      check(other()).equals((settings: null, seconds: 10));
    });

    onTime('keeps what was saved while a read was out', _Server.new,
        (time, server, cache, turn) {
      cache.remember(_account, _settings);
      final before = turn();
      final saved = cache.saving(_account);
      final during = turn();
      saved(_newer);
      final after = turn();
      check(server.reads).equals(3);

      for (final read in server.hanging) {
        read.complete(_settings);
      }
      time.flushMicrotasks();
      check(before()?.settings).equals(_settings);
      check(during()?.settings).equals(_settings);
      check(after()).isNotNull();
    });

    onTime('is not put back by a read from before a save', _Server.new,
        (time, server, cache, turn) {
      cache.remember(_account, _settings);
      turn();
      cache.saving(_account)(_newer);
      server.hanging.single.complete(_settings);
      time.flushMicrotasks();
      check(cache.copyFor(_account)).isNotNull().deepEquals(_newer);
    });

    onTime("takes a save over the server's defaults, and goes when nobody "
        'knows whether it was stored', _Server.new,
        (time, server, cache, turn) {
      cache.remember(_account, const {
        'ui': {'system': 'Answer briefly.', 'memory': true},
      });
      cache.saving(_account)(_newer);
      check(cache.copyFor(_account)).isNotNull().deepEquals({
        'ui': {'system': 'Answer at length.', 'memory': true},
      });
      cache.saving(_account)(null);
      check(cache.copyFor(_account)).isNull();
    });

    onTime('is not made of a save alone, and goes when a setting was taken '
        "away: the server's default may be in effect", _Server.new,
        (time, server, cache, turn) {
      cache.saving(_account)(_newer);
      check(cache.copyFor(_account)).isNull();
      cache.remember(_account, _settings);
      cache.saving(_account)(const {
        'ui': {'system': null},
      });
      check(cache.copyFor(_account)).isNull();
    });
  });

  onTime('a message stored and sent at once reads once',
      () => _Server([_settings]), (time, server, cache, turn) {
    turn(brief: true);
    time.elapse(const Duration(seconds: 5));
    check(turn()()).equals((settings: _settings, seconds: 0));
    check(server.reads).equals(1);
    // One that needs a personal tool server asks for itself.
    turn(fresh: true);
    check(server.reads).equals(2);
  });

  onTime('a read serves no turn asked for later', () => _Server([_settings]),
      (time, server, cache, turn) {
    turn();
    time.elapse(const Duration(seconds: 6));
    turn();
    check(server.reads).equals(2);
  });
}
