import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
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

DioException _error(
  DioExceptionType type, [
  int? status,
  Object? body,
  List<String> kinds = const ['application/json'],
]) {
  final request = RequestOptions(path: '/api/v1/users/user/settings');
  return DioException(
    requestOptions: request,
    type: type,
    response: status == null
        ? null
        : Response(
            requestOptions: request,
            statusCode: status,
            data: body,
            headers: Headers.fromMap({Headers.contentTypeHeader: kinds}),
          ),
  );
}

DioException _refused(int status, [Object? body, List<String>? kinds]) =>
    _error(
      DioExceptionType.badResponse,
      status,
      body,
      kinds ?? const ['application/json'],
    );

/// FastAPI's own answers for a route it lacks.
const _notFound = {'detail': 'Not Found'};
const _notAllowed = {'detail': 'Method Not Allowed'};

final _noRoute = DioException.connectionError(
  requestOptions: RequestOptions(),
  reason: 'refused',
  error: const TailscaleRouteRefused(TailscaleRefusalReason.noRoute),
);

typedef _Reads =
    void Function() Function(Map<String, dynamic> settings);

/// A server that answers the reads in turn, and hangs after [answers].
class _Server {
  _Server([this.answers = const []]);

  final List<Object> answers;
  final hanging = <Completer<Map<String, dynamic>>>[];
  int reads = 0;

  /// Whether the last turn got only what was kept for it.
  bool? kept;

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
        String? answerId,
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
        answerId,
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
              answerId: answerId,
            )
            .then((answer) {
              server.kept = answer?.kept;
              return answer?.settings;
            }, onError: (_) => null)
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
      time.elapse(const Duration(seconds: 6));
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

      // One that is there already was read before the message was sent.
      cache.remember(_account, _settings);
      final kept = turn(brief: true);
      time.elapse(const Duration(seconds: 3));
      check(kept()).equals((settings: _settings, seconds: 3));
      check(server.kept).equals(true);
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
    ('404 of its own: no such settings', _refused(404, _notFound), const {}, 1),
    ('405 of its own: no such settings', _refused(405, _notAllowed), const {}, 1),
    (
      '404 of its own whose kind a proxy said twice',
      _refused(404, _notFound, ['application/json', 'text/html']),
      const {},
      1,
    ),
    (
      '404 of its own with more in it: a proxy',
      _refused(404, {..._notFound, 'error': 'upstream unavailable'}),
      null,
      2,
    ),
    ('404 in JSON of another', _refused(404, {'error': 'no route'}), null, 2),
    ('404 without a body', _refused(404), null, 2),
    ('404 in words', _refused(404, 'Not Found', ['text/plain']), null, 2),
    ('404 as a page', _refused(404, '<html></html>', ['text/html']), null, 2),
    ('200 as a page', _refused(200, '<html></html>', ['text/html']), null, 2),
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

  onTime('a refusal by Tailscale is told as one, not tried again, and only '
      'without a copy', () => _Server([_noRoute, _noRoute]),
      (time, server, cache, turn) {
    Object? told;
    cache
        .read(
          _account,
          first: server.read,
          again: server.read,
          current: () => true,
        )
        .then<void>((_) {}, onError: (Object error) => told = error);
    time.flushMicrotasks();
    check(tailscaleRefusalIn(told)).isNotNull();
    check(server.reads).equals(1);

    cache.remember(_account, _settings);
    time.elapse(const Duration(seconds: 6));
    check(turn()()?.settings).equals(_settings);
  });

  // Its account can be gone by then, and with it what tells whose it is.
  onTime('a read ends also when its answer cannot be kept',
      () => _Server([_settings]), (time, server, cache, turn) {
    Map<String, dynamic>? got;
    cache
        .read(
          _account,
          first: server.read,
          again: server.read,
          current: () => throw StateError('gone'),
        )
        .then<void>((answer) => got = answer?.settings);
    time.flushMicrotasks();
    check(got).equals(_settings);
    check(cache.copyFor(_account)).isNull();
  });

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
      time.elapse(const Duration(seconds: 6));
      turn();
      final other = turn(owner: 'account-2');
      check(server.reads).equals(2);
      time.elapse(const Duration(seconds: 10));
      check(other()).equals((settings: null, seconds: 10));
    });

    // It is one whole answer of the server: the last one asked for after the
    // account's last save.
    for (final (what, events, kept) in <(
      String,
      void Function(_Reads read, OpenWebUiUserSettingsCache cache),
      Map<String, dynamic>?,
    )>[
      (
        'another account saves, and nobody knows whether it was stored',
        (read, cache) {
          read(_settings)();
          cache.saving('account-2')();
        },
        _settings,
      ),
      (
        'a save is through: what it held does not show which of the '
            "server's defaults are in effect",
        (read, cache) {
          read(_settings)();
          cache.saving(_account)();
        },
        null,
      ),
      (
        'a read from before a save ends after it',
        (read, cache) {
          final before = read(_settings);
          cache.saving(_account)();
          before();
        },
        null,
      ),
      (
        'a read during a save ends before it',
        (read, cache) {
          final saved = cache.saving(_account);
          read(_settings)();
          saved();
        },
        null,
      ),
      (
        'a save ends while a later one is under way',
        (read, cache) {
          final saved = cache.saving(_account);
          final later = cache.saving(_account);
          saved();
          read(_settings)();
          later();
        },
        null,
      ),
      (
        'it is read after the save',
        (read, cache) {
          read(_settings)();
          cache.saving(_account)();
          read(_newer)();
        },
        _newer,
      ),
      (
        'the account signs out',
        (read, cache) {
          read(_settings)();
          cache.clear();
        },
        null,
      ),
      (
        'the account signs out while a read is out, and a save',
        (read, cache) {
          final before = read(_settings);
          final saved = cache.saving(_account);
          cache.clear();
          before();
          saved();
        },
        null,
      ),
      (
        'the account is read again after it signed out',
        (read, cache) {
          read(_settings)();
          cache.clear();
          read(_newer)();
        },
        _newer,
      ),
      (
        'an older read answers after a newer one',
        (read, cache) {
          final older = read(_settings);
          read(_newer)();
          older();
        },
        _newer,
      ),
    ]) {
      test('${kept == null ? 'goes' : 'stays the newest'} when $what', () {
        final cache = OpenWebUiUserSettingsCache();
        events((settings) {
          final began = cache.begin();
          return () => cache.remember(_account, settings, began: began);
        }, cache);
        check(cache.copyFor(_account)).equals(kept);
      });
    }

    onTime('is what a turn overtaken by a save asks for once more, within the '
        'same time', _Server.new, (time, server, cache, turn) {
      final overtaken = turn();
      time.elapse(const Duration(seconds: 4));
      cache.saving(_account)();
      server.hanging.single.complete(_settings);
      time.flushMicrotasks();
      check(overtaken()).isNull();
      check(server.reads).equals(2);

      final alone = turn();
      check(server.reads).equals(2);
      time.elapse(const Duration(seconds: 2));
      server.hanging.last.complete(_newer);
      time.flushMicrotasks();
      check(overtaken()).equals((settings: _newer, seconds: 6));
      check(alone()).equals((settings: _newer, seconds: 2));
    });

    // What a turn waits for, and for how long, can change while it waits.
    for (final (what, fails) in [
      ('while its read hangs', false),
      ('before its read fails', true),
    ]) {
      onTime('is asked for anew as a save ends $what', _Server.new,
          (time, server, cache, turn) {
        final got = turn();
        time.elapse(const Duration(seconds: 2));
        final saved = cache.saving(_account);
        if (fails) {
          server.hanging.single.completeError(
            _error(DioExceptionType.receiveTimeout),
          );
        }
        time.flushMicrotasks();
        check(server.reads).equals(1);
        saved();
        time.flushMicrotasks();
        check(server.reads).equals(2);
        time.elapse(const Duration(seconds: 1));
        server.hanging.last.complete(_newer);
        time.flushMicrotasks();
        check(got()).equals((settings: _newer, seconds: 3));
      });
    }

    onTime('is waited for 10 seconds once a save took the copy', _Server.new,
        (time, server, cache, turn) {
      cache.remember(_account, _settings);
      time.elapse(const Duration(seconds: 6));
      final got = turn();
      time.elapse(const Duration(seconds: 1));
      cache.saving(_account)();
      time.elapse(const Duration(seconds: 8));
      check(got()).isNull();
      server.hanging.last.complete(_newer);
      time.flushMicrotasks();
      check(got()).equals((settings: _newer, seconds: 9));
    });

    onTime('that counted as a turn asked still does as its wait ends',
        _Server.new, (time, server, cache, turn) {
      cache.remember(_account, _settings);
      time.elapse(const Duration(minutes: 59, seconds: 59));
      final got = turn();
      time.elapse(const Duration(seconds: 3));
      check(got()).equals((settings: _settings, seconds: 3));
      check(cache.copyFor(_account)).isNull();
    });

    for (final (how, end) in [
      ('answers', (Completer<Map<String, dynamic>> read) => read.complete(_settings)),
      ('fails', (Completer<Map<String, dynamic>> read) =>
          read.completeError(StateError('signed out'))),
      ('hangs', (_) {}),
    ]) {
      onTime('is asked for no more once the account signed out, though the read '
          '$how', _Server.new, (time, server, cache, turn) {
        final got = turn();
        time.elapse(const Duration(seconds: 1));
        cache.clear();
        end(server.hanging.single);
        time.flushMicrotasks();
        check(got()).equals((settings: null, seconds: 1));
        time.elapse(const Duration(seconds: 20));
        check(server.reads).equals(1);
      });
    }

    onTime('is not asked for a third time, nor past the time', _Server.new,
        (time, server, cache, turn) {
      final late = turn();
      time.elapse(const Duration(seconds: 9));
      cache.saving(_account)();
      server.hanging.single.complete(_settings);
      time.elapse(const Duration(seconds: 1));
      check(server.reads).equals(2);
      check(late()).equals((settings: null, seconds: 10));
    });

    onTime('is asked for once the save under way is through', _Server.new,
        (time, server, cache, turn) {
      final saved = cache.saving(_account);
      final later = cache.saving(_account);
      final got = turn();
      saved();
      time.elapse(const Duration(seconds: 1));
      check(server.reads).equals(0);
      later();
      time.flushMicrotasks();
      check(server.reads).equals(1);
      server.hanging.single.complete(_newer);
      time.flushMicrotasks();
      check(got()).equals((settings: _newer, seconds: 1));
    });

    onTime('is not waited for once the account signed out during a save',
        _Server.new, (time, server, cache, turn) {
      final saved = cache.saving(_account);
      final got = turn();
      time.elapse(const Duration(seconds: 1));
      cache.clear();
      time.flushMicrotasks();
      check(got()).equals((settings: null, seconds: 1));
      saved();
      time.elapse(const Duration(seconds: 20));
      check(server.reads).equals(0);
    });

    onTime('is not asked for while a save hangs, however long', _Server.new,
        (time, server, cache, turn) {
      cache.saving(_account);
      final got = turn();
      time.elapse(const Duration(seconds: 10));
      check(got()).equals((settings: null, seconds: 10));
      check(server.reads).equals(0);
    });

    for (final fresh in [false, true]) {
      onTime('serves a turn ${fresh ? 'that takes no copy ' : ''}at once when '
          'the settings page reads it meanwhile', _Server.new,
          (time, server, cache, turn) {
        final got = turn(fresh: fresh);
        time.elapse(const Duration(seconds: 1));
        cache.remember(_account, _newer);
        time.flushMicrotasks();
        check(got()).equals((settings: _newer, seconds: 1));
      });
    }

    onTime('serves a turn whose own read is older', _Server.new,
        (time, server, cache, turn) {
      final overtaken = turn();
      cache.remember(_account, _newer);
      server.hanging.single.complete(_settings);
      time.flushMicrotasks();
      check(overtaken()?.settings).equals(_newer);
    });
  });

  group('what a read brought counts by when the message was sent', () {
    for (final fresh in [false, true]) {
      onTime('stored and sent, however far apart, it reads once'
          '${fresh ? ', also when it takes nothing older' : ''}; sent again, '
          'once more', () => _Server([_settings, _newer]),
          (time, server, cache, turn) {
        cache.noteSent('answer');
        turn(brief: true, answerId: 'answer');
        time.elapse(const Duration(minutes: 20));
        final sending = turn(answerId: 'answer', fresh: fresh);
        check(sending()).equals((settings: _settings, seconds: 0));
        check(server.kept).equals(false);
        check(server.reads).equals(1);

        check(turn(answerId: 'answer', fresh: fresh)()?.settings)
            .equals(_newer);
        check(server.reads).equals(2);
      });
    }

    onTime('the settings page\'s read of a moment before is not the '
        'message\'s', _Server.new, (time, server, cache, turn) {
      cache.remember(_account, _settings);
      cache.noteSent('answer');
      final got = turn(answerId: 'answer');
      check(server.reads).equals(1);
      time.elapse(const Duration(seconds: 3));
      check(got()).equals((settings: _settings, seconds: 3));
      check(server.kept).equals(true);
    });

    onTime('a message whose time is not known reads for itself',
        () => _Server([_newer]), (time, server, cache, turn) {
      cache.remember(_account, _settings);
      check(turn(answerId: 'from before a restart')())
          .equals((settings: _newer, seconds: 0));
      check(server.kept).equals(false);
    });

    onTime('one that takes nothing older joins no read from before it, nor '
        'what the settings page read by then', _Server.new,
        (time, server, cache, turn) {
      turn();
      time.elapse(const Duration(seconds: 1));
      cache.remember(_account, _settings);
      final got = turn(fresh: true);
      check(got()).isNull();
      check(server.reads).equals(2);
      server.hanging.last.complete(_newer);
      time.flushMicrotasks();
      check(got()).equals((settings: _newer, seconds: 0));
      check(server.kept).equals(false);
    });
  });

  onTime('a read serves no turn asked for later', () => _Server([_settings]),
      (time, server, cache, turn) {
    turn();
    time.elapse(const Duration(seconds: 6));
    turn();
    check(server.reads).equals(2);
  });
}
