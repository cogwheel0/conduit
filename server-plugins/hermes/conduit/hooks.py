"""Reply pushes from the agent's turn hooks.

Hermes fires ``pre_llm_call`` as every turn begins, and ``post_llm_call`` and
then ``on_session_end`` as it ends, synchronously on the agent thread
(``agent/turn_context.py``, ``agent/turn_finalizer.py``). The first hook notes
what is watched, the second only remembers the reply, and the third decides
what it was:

* finished turn -> ``reply`` with the final text,
* ``failed`` and not ``interrupted`` -> ``reply_failed``,
* interrupted -> nothing.

Only sessions Conduit started push. A ``mobile`` session is a Conduit desktop
chat on a dashboard without a session authority (``source: "mobile"``). Any
other session, whatever platform it runs as (``api_server``, or ``local`` for a
desktop-mode chat on a session authority), pushes only while Conduit holds a
``watch`` on it, so Open WebUI, Hermes Desktop's own chats and other clients
sharing the server stay quiet. Hermes moves a compressed chat to a new session,
mid-turn too, so a reply in a compression continuation of a watched session
pushes as that session, the chat Conduit knows. Cron runs reach devices only
through ``deliver: conduit``.

When a run in such a session stops to wait for the person (an approval, a
question, a password), Hermes fires ``on_human_input_request`` and, once the
wait ends, ``on_human_input_resolved`` with the same ``request_id``. A prompt
still open after ``WAITING_GRACE_SECONDS`` pushes ``waiting`` to the devices
that asked for that kind, with the chat's title and none of the prompt's text.

Whether a reply pushes is decided once, as its turn ends: against the watches read then and those
read as the turn began (``pre_llm_call``). A prompt's push is decided so as it comes due, and before
each new try. The two together, since a session's watch is everybody's: a voice call ends it with an ``unwatch``, as its
own replies are heard, and must not take along the reply another device was still waiting for. The
call's own turn begins after its ``unwatch``, also when Hermes queued it. Neither an ``unwatch`` nor a
``watch`` landing while a push waits for a send thread changes it. What can't
be decided yet is looked at again until one deadline, and then dropped: a reply only while
``state.db`` can't be read, never for a watch that comes after its turn; a prompt while no watch
covers it, since it stays true for as long as it is open.

Sending happens on daemon threads behind bounded queues, so a slow relay never holds up a turn and
nothing here can raise into Hermes. A reply is sent once. A prompt is worth more, since the run stands
still until it is answered: it is kept until it settles or every device that wants it has accepted its
push, and a push that failed in passing is sent again, with the same dedup key, for up to
``PROMPT_NEWS_SECONDS`` after the prompt opened. Each new try asks again which devices still want
the kind and, before each of them, whether the chat is still covered.
"""

from __future__ import annotations

import logging
import os
import queue
import random
import sqlite3
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, FrozenSet, Iterator, NamedTuple, Optional, Tuple

from . import sender
from .store import MAX_WATCH_TTL, Store

logger = logging.getLogger(__name__)

ALWAYS_PUSH = ("mobile",)
# An API server turn always reaches the send, which logs a skipped one. Any other platform does only
# while Conduit watches some session, so Hermes Desktop's and other surfaces' turns cost one small read.
ALWAYS_CHECKED = ("api_server",)
# The session sources Conduit's chats have, also as `created_source` where the row is stored `local`: a
# desktop-mode chat, asked for as `gui`, is `local` created by `desktop` on a session authority.
CONDUIT_SOURCES = frozenset({"api_server", "mobile", "gui", "desktop"})
_PENDING_MAX = 256
_PENDING_TTL = 900.0
_MISSING: Any = object()
# How far up a compressed chat's lineage a reply's session is matched to a watch: Hermes's own
# bound for the same walks (real lineages run some 180 deep).
MAX_LINEAGE_HOPS = 1000
# The lookup runs on the send threads every profile in the process shares, for replies nobody may
# watch: a busy `state.db` (seconds) or a walk past its budget reads as no watch, never as a wait.
LINEAGE_BUSY_TIMEOUT = 0.05
# A prompt answered within this many seconds (on any device) pushes nothing.
WAITING_GRACE_SECONDS = 10.0
_PROMPTS_MAX = 256
LINEAGE_BUDGET = 0.1
# A reply or prompt on a profile with a device and no watch yet: Conduit's first watch can land before
# the turn ends or the prompt is due. Few are kept, and only in place of each other, so other clients'
# turns never push out a watched chat's.
_FIRST_TURNS_MAX = 8
# A reply from its turn's end, and a prompt from when it is due, is looked at again this often, until
# this long after.
RECHECK_SECONDS = 1.0
RECHECK_WINDOW = 5.0
# The waits before a waiting push that failed in passing is sent again; the last one repeats. Each is
# made up to a fifth longer at random, so servers cut off together don't come back together.
AGAIN_AFTER_SECONDS = (10.0, 20.0, 30.0, 60.0)
AGAIN_SPREAD = 0.2
# From this age a device shows a waiting push quietly (PROTOCOL.md section 7).
PROMPT_NEWS_SECONDS = 900.0


# The session a child continues after a compression, as Hermes's tip walk reads the edge: the one
# that admits a `/v1/runs` turn and lists the chat (`_CHAIN_STEP_SQL`, through `get_compression_tip`
# and `get_compression_chain`). The parent ended by compression, and the child is the one child the
# step picks: no tool session and no fork marker at all (a worker's compression copies its parent's
# onto the continuation), not a row a subagent created under a chat, ranked as the step ranks them.
def _config(alias: str, key: str) -> str:
    return (f"json_extract(CASE WHEN json_valid({alias}.model_config) THEN {alias}.model_config"
            f" ELSE json_object() END, '$.{key}')")


def _continues(child: str) -> str:
    return "".join(
        f" AND {_config(child, marker)} IS NULL"
        for marker in ("_branched_from", "_delegate_from", "_reset_from")
    ) + f" AND COALESCE({child}.source, '') != 'tool'"


# Hermes's `_SUBAGENT_CHILD_CLAUSE` at its pin: a chat's continuation is never a row its subagent
# created, unless the chat adopted it (`_chat_adopted`); a worker's own segments continue each other.
def _not_a_subagent_row(child: str, parent: str) -> str:
    worker_parent = (
        f"((COALESCE({parent}.created_source, '') = 'subagent' OR COALESCE({parent}.source, '') = 'subagent'"
        f" OR COALESCE({_config(parent, '_delegate_from')}, '') <> '')"
        f" AND {_config(parent, '_chat_adopted')} IS NULL)")
    delegate_child = (
        f"((COALESCE({_config(child, '_delegate_from')}, '') <> ''"
        f" OR COALESCE({child}.created_source, '') = 'subagent')"
        f" AND {_config(child, '_reset_from')} IS NULL AND {_config(child, '_chat_adopted')} IS NULL)")
    return f" AND NOT (NOT {worker_parent} AND {delegate_child})"


# Hermes's `_sql_session_last_active` at its pin: the freshest of `last_activity_at` and the newest
# message, else `started_at`, each only inside its epoch window.
_EPOCH_WINDOW = "BETWEEN 0.0 AND 4200000000.0"


def _last_active(alias: str) -> str:
    newest_message = (f"(SELECT MAX(m.timestamp) FROM messages m WHERE m.session_id = {alias}.id"
                      f" AND m.timestamp {_EPOCH_WINDOW})")
    return (f"COALESCE((SELECT MAX(a.v) FROM (SELECT {alias}.last_activity_at AS v UNION ALL"
            f" SELECT {newest_message}) a WHERE a.v {_EPOCH_WINDOW}),"
            f" (SELECT w.v FROM (SELECT {alias}.started_at AS v) w WHERE w.v {_EPOCH_WINDOW}))")


def _compression_parent_sql(subagent_clause: bool) -> str:
    return (
        "SELECT p.id FROM sessions c JOIN sessions p ON p.id = c.parent_session_id"
        " WHERE c.id = ? AND p.end_reason = 'compression' AND c.id = ("
        "SELECT s.id FROM sessions s WHERE s.parent_session_id = p.id" + _continues("s")
        + (_not_a_subagent_row("s", "p") if subagent_clause else "")
        + " ORDER BY CASE WHEN s.end_reason = 'compression' THEN 0 WHEN s.ended_at IS NULL THEN 1"
        f" ELSE 2 END, {_last_active('s')} DESC, s.started_at DESC, s.id DESC LIMIT 1)"
    )


_COMPRESSION_PARENT_SQL = _compression_parent_sql(True)
# A store from before `created_source` (Hermes 0.21.x) has no subagent-created row without the
# `_delegate_from` marker already refused, so Hermes drops the clause there too
# (`_CHAIN_STEP_SQL_WITHOUT_CREATED`).
_COMPRESSION_PARENT_SQL_WITHOUT_CREATED = _compression_parent_sql(False)


def _hermes_home() -> Path:
    from hermes_constants import get_hermes_home

    return Path(get_hermes_home())


class _Reply(NamedTuple):
    at: float
    platform: str
    text: str
    home: Path


class _Turn(NamedTuple):
    """A turn now running that began while Conduit watched some session, and which those were."""
    at: float
    session_id: str
    home: Path
    watched: FrozenSet[str]


class _Job(NamedTuple):
    kind: str
    home: Path
    platform: str
    session_id: str
    turn_id: str
    text: str
    watched: FrozenSet[str]
    deadline: float


class _Prompt(NamedTuple):
    platform: str
    session_id: str
    home: Path
    first: bool = False
    opened: float = 0.0
    opened_at: float = 0.0  # on the wall clock, for the devices


class _Again(NamedTuple):
    """A device a waiting push goes to again: how often it failed there, and when it is next due."""
    failed: int
    at: float


_pending: Dict[Tuple[str, str], _Reply] = {}
_first_turns: Dict[Tuple[str, str], _Reply] = {}
# By turn id, which stays the same when Hermes moves a chat to a new session mid-turn.
_running: Dict[str, _Turn] = {}
_pending_lock = threading.Lock()
_prompts: Dict[str, _Prompt] = {}
_prompts_lock = threading.Lock()


class Dispatcher:
    """A small bounded queue drained by daemon threads (they never block exit)."""

    def __init__(
        self, workers: int = 2, maxsize: int = 64, name: str = "conduit-push", drops: bool = True,
    ) -> None:
        self._drops = drops
        self._workers = workers
        self._name = name
        self._queue: "queue.Queue[Tuple[Callable[..., Any], tuple]]" = queue.Queue(maxsize=maxsize)
        self._lock = threading.Lock()
        self._pid: Optional[int] = None

    def _start(self) -> None:
        with self._lock:
            if self._pid == os.getpid():
                return
            self._pid = os.getpid()
            for index in range(self._workers):
                threading.Thread(
                    target=self._loop, name=f"{self._name}-{index}", daemon=True,
                ).start()

    def submit(self, fn: Callable[..., Any], *args: Any) -> bool:
        self._start()
        try:
            self._queue.put_nowait((fn, args))
            return True
        except queue.Full:
            if self._drops:
                logger.warning("conduit push: send queue full, dropped a push")
            return False

    def _loop(self) -> None:
        while True:
            fn, args = self._queue.get()
            try:
                fn(*args)
            except Exception as error:
                logger.warning("conduit push: background send failed (%s)", type(error).__name__)
            finally:
                self._queue.task_done()

    def join(self) -> None:
        """Waits until every queued push has been handled (tests)."""
        self._queue.join()


dispatcher = Dispatcher()
# Waiting pushes have their own small lanes: a slow endpoint or a burst of prompts can delay a waiting
# push, never a reply's place in the queue above or a reply's send thread. Sending again has a lane of
# its own, so an endpoint that keeps failing never holds up another prompt's first try.
waiting_dispatcher = Dispatcher(workers=1, maxsize=8, name="conduit-push-waiting", drops=False)
waiting_again_dispatcher = Dispatcher(workers=1, maxsize=8, name="conduit-push-again", drops=False)


class _Scheduler:
    """Runs ``fn(*args)`` once, ``delay`` seconds after ``call_later``, unless cancelled first. One
    daemon thread serves every pending key; at most ``_PROMPTS_MAX`` prompts are pending."""

    def __init__(self) -> None:
        self._cond = threading.Condition()
        self._due: Dict[Any, Tuple[float, Callable[..., Any], tuple]] = {}
        self._pid: Optional[int] = None

    def call_later(self, key: Any, delay: float, fn: Callable[..., Any], *args: Any) -> None:
        with self._cond:
            if self._pid != os.getpid():
                self._pid = os.getpid()
                threading.Thread(target=self._loop, name="conduit-push-timer", daemon=True).start()
            self._due[key] = (time.monotonic() + delay, fn, args)
            self._cond.notify()

    def cancel(self, key: Any) -> None:
        with self._cond:
            self._due.pop(key, None)

    def pending(self) -> int:
        with self._cond:
            return len(self._due)

    def _loop(self) -> None:
        while True:
            with self._cond:
                now = time.monotonic()
                ready = [key for key, (at, _, _) in self._due.items() if at <= now]
                if not ready:
                    soonest = min((at for at, _, _ in self._due.values()), default=None)
                    self._cond.wait(None if soonest is None else soonest - now)
                    continue
                jobs = [self._due.pop(key) for key in ready]
            for _, fn, args in jobs:
                try:
                    fn(*args)
                except Exception as error:
                    logger.warning("conduit push: scheduled check failed (%s)", type(error).__name__)


scheduler = _Scheduler()


def session_title(home: Path, session_id: str) -> str:
    """The session's title from ``state.db`` when it already has one, else ""."""
    path = Path(home) / "state.db"
    if not path.is_file():
        return ""
    try:
        conn = sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=0.5)
        try:
            row = conn.execute("SELECT title FROM sessions WHERE id = ?", (session_id,)).fetchone()
        finally:
            conn.close()
    except Exception:
        return ""
    return str(row[0]) if row and row[0] else ""


def compression_ancestors(home: Path, session_id: str) -> Iterator[str]:
    """``session_id``'s compression ancestors, nearest first, from ``state.db`` read-only.

    A missing file has none. A busy or unreadable file, an older schema, the time budget or the hop
    limit raises: the walk did not reach the end.
    """
    path = Path(home) / "state.db"
    if not path.is_file():
        return
    conn = sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=LINEAGE_BUSY_TIMEOUT)
    try:
        # One indexed lookup per hop; `seen` guards a cycle.
        current, seen = session_id, {session_id}
        deadline = time.monotonic() + LINEAGE_BUDGET
        sql = _COMPRESSION_PARENT_SQL
        for _ in range(MAX_LINEAGE_HOPS):
            if time.monotonic() > deadline:
                raise TimeoutError("lineage budget")
            try:
                row = conn.execute(sql, (current,)).fetchone()
            except sqlite3.OperationalError as error:
                if sql is _COMPRESSION_PARENT_SQL_WITHOUT_CREATED or "created_source" not in str(error):
                    raise
                sql = _COMPRESSION_PARENT_SQL_WITHOUT_CREATED
                row = conn.execute(sql, (current,)).fetchone()
            if row is None or row[0] in seen:
                return
            current = str(row[0])
            seen.add(current)
            yield current
        raise TimeoutError("lineage hops")
    finally:
        conn.close()


def conduit_uses(home: Path, session_id: str) -> bool:
    """Whether ``session_id`` is of a kind Conduit's chats are (``CONDUIT_SOURCES``), not a messaging,
    CLI or cron session. One Hermes has no source for passes: a first watch can come before its
    session's row, and an older Hermes has no ``created_source``. Raises when the lookup fails."""
    path = Path(home) / "state.db"
    if not path.is_file():
        return True
    conn = sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=LINEAGE_BUSY_TIMEOUT)
    try:
        try:
            row = conn.execute(
                "SELECT source, created_source FROM sessions WHERE id = ?", (session_id,)).fetchone()
        except sqlite3.OperationalError as error:
            if "no such column: created_source" not in str(error):
                raise
            row = conn.execute("SELECT source, NULL FROM sessions WHERE id = ?", (session_id,)).fetchone()
    finally:
        conn.close()
    source, created = row or (None, None)
    if source == "local":
        source = created
    return not source or source in CONDUIT_SOURCES


def watched_session(home: Path, session_id: str, watched: FrozenSet[str]) -> Optional[str]:
    """``session_id``, or the nearest compression ancestor of it in ``watched``, else None; None too
    for a watch on a session of a kind Conduit doesn't use, stored before Hermes had its row or by an
    older plugin. Raises when ``state.db`` can't say: that is no answer, and never an approval."""
    if not watched:
        return None
    if session_id in watched:
        found: Optional[str] = session_id
    else:
        found = next((a for a in compression_ancestors(home, session_id) if a in watched), None)
    return found if found is not None and conduit_uses(home, found) else None


def _watched(home: Path) -> FrozenSet[str]:
    """The sessions Conduit watches now; none when the store can't be read."""
    try:
        return frozenset(Store(home).watched(time.time()))
    except Exception:
        return frozenset()


def _may_push(platform: Any, home: Path) -> bool:
    """A cheap check on the agent thread: a ``mobile`` session always may push, any other only while
    Conduit watches some session on this profile. The send decides which, lineage included."""
    if platform in ALWAYS_PUSH or platform in ALWAYS_CHECKED:
        return True
    try:
        return bool(Store(home).watched(time.time()))
    except Exception:
        return False


def _capture_into(
    platform: Any, home: Path, now: float, turn_id: str,
) -> Optional[Dict[Tuple[str, str], _Reply]]:
    """Where the agent thread keeps a finished reply until its turn ends, if anywhere."""
    if turn_id in _running or _may_push(platform, home):
        return _pending
    try:
        return _first_turns if Store(home).subscriptions(now) else None
    except Exception:
        return None


def _pushed_session(
    home: Path, platform: str, session_id: str, watched: FrozenSet[str],
) -> Optional[str]:
    """The session a push for ``session_id`` names, or None when ``watched`` doesn't cover it. Raises
    as ``watched_session`` does."""
    return session_id if platform in ALWAYS_PUSH else watched_session(home, session_id, watched)


def _log_unwatched(kind: str) -> None:
    logger.info("conduit push: kind=%s skipped=unwatched", kind)


def _send_reply(job: _Job) -> None:
    """Sends the reply if the watches read as its turn began or as it ended cover its chat."""
    now = time.time()
    try:
        session_id = _pushed_session(job.home, job.platform, job.session_id, job.watched)
    except Exception:
        if time.monotonic() + RECHECK_SECONDS <= job.deadline:
            scheduler.call_later(
                (job.session_id, job.turn_id), RECHECK_SECONDS, dispatcher.submit, _send_reply, job)
            return
        session_id = None
    if session_id is None:
        _log_unwatched(job.kind)
        return
    push = sender.reply_payload(
        job.kind, session_id, job.turn_id, session_title(job.home, session_id), job.text,
    )
    sender.deliver(job.home, push, now=now)


def _prune(replies: Dict[Tuple[str, str], _Reply], now: float) -> None:
    stale = [key for key, reply in replies.items() if now - reply.at > _PENDING_TTL]
    for key in stale:
        replies.pop(key, None)
    limit = _FIRST_TURNS_MAX if replies is _first_turns else _PENDING_MAX
    while len(replies) >= limit:
        replies.pop(next(iter(replies)))


def on_pre_llm_call(session_id: Any = None, turn_id: Any = None, platform: Any = None, **_: Any) -> None:
    """Remembers what is watched as a turn begins, until it ends. Hermes also hands over the prompt and
    the chat's history, which are left alone, and puts what a hook returns into the prompt: nothing."""
    try:
        if not session_id or not turn_id or platform in ALWAYS_PUSH:
            return None
        home = _hermes_home()
        watched = _watched(home)
        if not watched:
            return None
        now = time.time()
        with _pending_lock:
            # A turn that never said it ended: no longer than a watch can last.
            for key in [key for key, turn in _running.items() if now - turn.at > MAX_WATCH_TTL]:
                del _running[key]
            while len(_running) >= _PENDING_MAX:
                del _running[next(iter(_running))]
            _running[str(turn_id)] = _Turn(now, str(session_id), home, watched)
    except Exception as error:
        logger.warning("conduit push: pre_llm_call hook failed (%s)", type(error).__name__)
    return None


def _watched_as_it_began(home: Path, session_id: str) -> FrozenSet[str]:
    """What was watched as the turn now running in ``session_id`` began, here or in a session this one
    was compressed from; none without such a turn. Raises when the lineage can't be read."""
    with _pending_lock:
        turns = {turn.session_id: turn.watched for turn in _running.values() if turn.home == home}
    if not turns or session_id in turns:
        return turns.get(session_id, frozenset())
    return next((turns[a] for a in compression_ancestors(home, session_id) if a in turns), frozenset())


def on_post_llm_call(
    session_id: Any = None, turn_id: Any = None, assistant_response: Any = None,
    platform: Any = None, **_: Any,
) -> None:
    """Remembers a finished reply until ``on_session_end`` says how the turn ended."""
    try:
        home = _hermes_home()
        now = time.time()
        replies = _capture_into(platform, home, now, str(turn_id or "")) if session_id else None
        if replies is None:
            return None
        reply = _Reply(now, str(platform), assistant_response if isinstance(assistant_response, str) else "", home)
        with _pending_lock:
            _prune(replies, now)
            replies[(str(session_id), str(turn_id or ""))] = reply
    except Exception as error:
        logger.warning("conduit push: post_llm_call hook failed (%s)", type(error).__name__)
    return None


def on_session_end(
    session_id: Any = None, turn_id: Any = None, failed: Any = _MISSING, interrupted: Any = False,
    platform: Any = None, **_: Any,
) -> None:
    """Queues the reply (or failure) push for a turn that just ended."""
    try:
        if failed is _MISSING or not session_id:
            return None  # a session boundary (new/close), not the end of a turn
        key = (str(session_id), str(turn_id or ""))
        with _pending_lock:
            reply = _pending.pop(key, None) or _first_turns.pop(key, None)
            began = _running.pop(key[1], None)
        if interrupted:
            return None
        platform = reply.platform if reply else platform
        home = reply.home if reply else _hermes_home()
        watched = frozenset() if platform in ALWAYS_PUSH else _watched(home)
        if began is not None:
            watched |= began.watched
        if not watched and platform not in ALWAYS_PUSH and platform not in ALWAYS_CHECKED:
            return None
        if failed:
            kind, text = "reply_failed", (reply.text if reply else "")
        elif reply is not None:
            kind, text = "reply", reply.text
        else:
            return None
        deadline = time.monotonic() + RECHECK_WINDOW
        dispatcher.submit(_send_reply, _Job(kind, home, str(platform), key[0], key[1], text, watched, deadline))
    except Exception as error:
        logger.warning("conduit push: on_session_end hook failed (%s)", type(error).__name__)
    return None


def _pause(failed: int, asked: float) -> float:
    """How long to wait after failure number ``failed`` + 1: never less than the endpoint ``asked``."""
    pause = AGAIN_AFTER_SECONDS[min(failed, len(AGAIN_AFTER_SECONDS) - 1)]
    return max(pause, asked) + random.uniform(0.0, AGAIN_SPREAD * pause)


def _forget(request_id: str) -> None:
    with _prompts_lock:
        _prompts.pop(request_id, None)


def _is_news(request_id: str, prompt: _Prompt) -> bool:
    """Whether the prompt is still open, and not so old that its push would only be listed."""
    with _prompts_lock:
        if request_id not in _prompts:
            return False
    return time.monotonic() <= prompt.opened + PROMPT_NEWS_SECONDS


def _watch_ended(prompt: _Prompt) -> bool:
    """Whether the prompt's chat is no longer covered (``_covering``): only when that is certain, since
    what can't be read now must not cost the person the alert."""
    if prompt.platform in ALWAYS_PUSH:
        return False
    try:
        watched = frozenset(Store(prompt.home).watched(time.time(), strict=True))
        return _covering(prompt.home, prompt.platform, prompt.session_id, watched) is None
    except Exception:
        return False


def _queue_waiting(request_id: str, session_id: str, again: Optional[Dict[str, _Again]] = None) -> None:
    """Puts a prompt's push on its lane, its first try or the devices of ``again``. A full lane is
    asked again shortly, for as long as the prompt is open and news."""
    with _prompts_lock:
        prompt = _prompts.get(request_id)
    if prompt is None:
        return
    lane = waiting_dispatcher if again is None else waiting_again_dispatcher
    if lane.submit(_send_waiting, request_id, session_id, again):
        return
    if time.monotonic() + RECHECK_SECONDS > prompt.opened + PROMPT_NEWS_SECONDS:
        logger.warning("conduit push: kind=waiting gave_up=queue_full")
        _forget(request_id)
        return
    scheduler.call_later(request_id, RECHECK_SECONDS, _queue_waiting, request_id, session_id, again)


def _send_waiting(request_id: str, session_id: str, again: Optional[Dict[str, _Again]]) -> None:
    with _prompts_lock:
        prompt = _prompts.get(request_id)
    if prompt is None:
        return  # answered while this push waited for a send thread: nothing to say
    if not _is_news(request_id, prompt):
        logger.warning("conduit push: kind=waiting gave_up=late")
        _forget(request_id)
        return
    if again is not None and _watch_ended(prompt):
        _log_unwatched("waiting")
        _forget(request_id)
        return
    now = time.monotonic()
    due = None if again is None else {sid for sid, wait in again.items() if wait.at <= now}
    left = {} if again is None else {sid: wait for sid, wait in again.items() if wait.at > now}
    title = session_title(prompt.home, session_id)
    push = sender.waiting_payload(session_id, request_id, title, prompt.opened_at)

    def still() -> bool:
        return _is_news(request_id, prompt) and (again is None or not _watch_ended(prompt))

    answers = sender.attempt(prompt.home, push, only=due, now=time.time(), still=still)
    now, given_up = time.monotonic(), 0
    for answer in answers:
        if answer.again is None:
            continue
        failed = again[answer.sid].failed + 1 if again else 0
        at = now + _pause(failed, answer.again)
        if at > prompt.opened + PROMPT_NEWS_SECONDS:
            given_up += 1
        else:
            left[answer.sid] = _Again(failed, at)
    if given_up:
        logger.warning("conduit push: kind=waiting gave_up=%d", given_up)
    with _prompts_lock:
        if request_id not in _prompts:
            return
        if not left:
            del _prompts[request_id]
            return
    delay = max(min(wait.at for wait in left.values()) - now, 0.0)
    scheduler.call_later(request_id, delay, _queue_waiting, request_id, session_id, left)


def _covering(home: Path, platform: str, session_id: str, watched: FrozenSet[str]) -> Optional[str]:
    """The session a push for a prompt in ``session_id`` names: the one rule for its first push and for
    each new try. From ``watched``, the watches there are now, or from those as its turn began, for as
    long as that runs; None when neither covers it. Raises as ``watched_session`` does."""
    found = _pushed_session(home, platform, session_id, watched)
    if found is not None:
        return found
    return _pushed_session(home, platform, session_id, _watched_as_it_began(home, session_id))


def _covered(home: Path, platform: str, session_id: str) -> Optional[str]:
    """``_covering`` with the watches there are now; None too when what it takes can't be read."""
    try:
        return _covering(home, platform, session_id, frozenset() if platform in ALWAYS_PUSH else _watched(home))
    except Exception:
        return None


def _prompt_due(request_id: str, deadline: float) -> None:
    """Pushes a prompt still open whose own chat is watched now. While it isn't, a turn may be renewing
    a watch that just ran out, or the first one may be on its way: looked at again until ``deadline``."""
    with _prompts_lock:
        prompt = _prompts.get(request_id)
    if prompt is None:
        return
    session_id = _covered(prompt.home, prompt.platform, prompt.session_id)
    if session_id is not None:
        with _prompts_lock:
            # Known to be watched now: it no longer gives up its place to one that is not.
            if request_id in _prompts:
                _prompts[request_id] = prompt._replace(first=False)
        _queue_waiting(request_id, session_id)
        return
    if time.monotonic() + RECHECK_SECONDS <= deadline:
        scheduler.call_later(request_id, RECHECK_SECONDS, _prompt_due, request_id, deadline)
        return
    _log_unwatched("waiting")
    _forget(request_id)


def on_human_input_request(
    request_id: Any = None, session_id: Any = None, platform: Any = None, **_: Any,
) -> None:
    """Remembers a prompt the run now waits on, and checks on it after the grace period."""
    try:
        home = _hermes_home()
        if not session_id or not request_id:
            return None
        now = time.time()
        # A cheap check before anything is scheduled: a device asked for `waiting`. Whether the chat is
        # watched is decided as the prompt comes due; now it only says which places it may take.
        if not any(sender.wants(sub, "waiting") for sub in Store(home).subscriptions(now)):
            return None
        first = _covered(home, str(platform), str(session_id)) is None
        key = str(request_id)
        with _prompts_lock:
            # Prompts in a chat not known to be watched give up their places first, and only to each other,
            # never a watched or `mobile` prompt's.
            firsts = [other for other, prompt in _prompts.items() if prompt.first]
            over = len(firsts) + 1 - _FIRST_TURNS_MAX if first else 0
            if len(_prompts) >= _PROMPTS_MAX:
                over = max(over, 1)
            for oldest in firsts[:max(0, over)]:
                del _prompts[oldest]
                scheduler.cancel(oldest)
            if first and len(_prompts) >= _PROMPTS_MAX:
                return None
            while len(_prompts) >= _PROMPTS_MAX:
                oldest = next(iter(_prompts))
                del _prompts[oldest]
                scheduler.cancel(oldest)
            opened = time.monotonic()
            _prompts[key] = _Prompt(str(platform), str(session_id), home, first, opened, now)
        deadline = opened + WAITING_GRACE_SECONDS + RECHECK_WINDOW
        scheduler.call_later(key, WAITING_GRACE_SECONDS, _prompt_due, key, deadline)
    except Exception as error:
        logger.warning("conduit push: on_human_input_request hook failed (%s)", type(error).__name__)
    return None


def on_human_input_resolved(request_id: Any = None, **_: Any) -> None:
    """A prompt that was answered, timed out or withdrawn no longer pushes."""
    try:
        with _prompts_lock:
            _prompts.pop(str(request_id), None)
        scheduler.cancel(str(request_id))
    except Exception as error:
        logger.warning("conduit push: on_human_input_resolved hook failed (%s)", type(error).__name__)
    return None


def register(ctx) -> None:
    ctx.register_hook("pre_llm_call", on_pre_llm_call)
    ctx.register_hook("post_llm_call", on_post_llm_call)
    ctx.register_hook("on_session_end", on_session_end)
    ctx.register_hook("on_human_input_request", on_human_input_request)
    ctx.register_hook("on_human_input_resolved", on_human_input_resolved)
