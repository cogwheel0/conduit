"""Reply pushes from the agent's turn hooks.

Hermes fires ``post_llm_call`` and then ``on_session_end`` at the end of every
turn, synchronously on the agent thread (``agent/turn_finalizer.py``). The
first hook only remembers the reply; the second decides what it was:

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

Conduit ends a session's watch (``unwatch``) when a voice call starts answering in it: the
call's replies are heard, and must not also notify. A reply or prompt is judged against the
watches as they were when it ended, so one that ended before the ``unwatch`` still pushes, and a
``mobile`` session, which needs no watch, stays quiet from the ``unwatch`` until it is watched again.

Sending happens on two daemon threads behind a bounded queue, so a slow relay
never holds up a turn and nothing here can raise into Hermes.
"""

from __future__ import annotations

import logging
import os
import queue
import sqlite3
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, Iterator, NamedTuple, Optional, Set, Tuple

from . import sender
from .store import Store

logger = logging.getLogger(__name__)

ALWAYS_PUSH = ("mobile",)
# An API server turn always reaches the send, which logs a skipped one. Any other platform does only
# while Conduit watches some session, so Hermes Desktop's and other surfaces' turns cost one small read.
ALWAYS_CHECKED = ("api_server",)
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


class _Job(NamedTuple):
    kind: str
    home: Path
    platform: str
    session_id: str
    turn_id: str
    text: str
    # When the reply ended (its ``post_llm_call``), else when the turn did: it is judged against
    # the watches as they were then.
    at: Optional[float] = None


class _Prompt(NamedTuple):
    platform: str
    session_id: str
    home: Path
    first: bool = False


_pending: Dict[Tuple[str, str], _Reply] = {}
_first_turns: Dict[Tuple[str, str], _Reply] = {}
_pending_lock = threading.Lock()
_prompts: Dict[str, _Prompt] = {}
_prompts_lock = threading.Lock()


class Dispatcher:
    """A small bounded queue drained by daemon threads (they never block exit)."""

    def __init__(self, workers: int = 2, maxsize: int = 64, name: str = "conduit-push") -> None:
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
# Waiting pushes have their own small lane: a slow endpoint or a burst of prompts can drop a waiting
# push, never a reply's place in the queue above or a reply's send thread.
waiting_dispatcher = Dispatcher(workers=1, maxsize=8, name="conduit-push-waiting")


class _Scheduler:
    """Runs ``fn(*args)`` once, ``delay`` seconds after ``call_later``, unless cancelled first. One
    daemon thread serves every pending key; at most ``_PROMPTS_MAX`` are pending."""

    def __init__(self) -> None:
        self._cond = threading.Condition()
        self._due: Dict[str, Tuple[float, Callable[..., Any], tuple]] = {}
        self._pid: Optional[int] = None

    def call_later(self, key: str, delay: float, fn: Callable[..., Any], *args: Any) -> None:
        with self._cond:
            if self._pid != os.getpid():
                self._pid = os.getpid()
                threading.Thread(target=self._loop, name="conduit-push-timer", daemon=True).start()
            self._due[key] = (time.monotonic() + delay, fn, args)
            self._cond.notify()

    def cancel(self, key: str) -> None:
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
    """``session_id``'s compression ancestors, nearest first, as far as Hermes's tip walk goes.

    Reads ``state.db`` read-only; a missing file, an older schema, a busy database, the time budget
    or any error ends the walk there.
    """
    path = Path(home) / "state.db"
    if not path.is_file():
        return
    try:
        conn = sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=LINEAGE_BUSY_TIMEOUT)
    except Exception:
        return
    try:
        # One indexed lookup per hop; `seen` guards a cycle.
        current, seen = session_id, {session_id}
        deadline = time.monotonic() + LINEAGE_BUDGET
        sql = _COMPRESSION_PARENT_SQL
        for _ in range(MAX_LINEAGE_HOPS):
            if time.monotonic() > deadline:
                return
            try:
                row = conn.execute(sql, (current,)).fetchone()
            except sqlite3.OperationalError as error:
                if sql is _COMPRESSION_PARENT_SQL_WITHOUT_CREATED or "created_source" not in str(error):
                    return
                sql = _COMPRESSION_PARENT_SQL_WITHOUT_CREATED
                row = conn.execute(sql, (current,)).fetchone()
            if row is None or row[0] in seen:
                return
            current = str(row[0])
            seen.add(current)
            yield current
    except Exception:
        return
    finally:
        conn.close()


def _nearest(home: Path, session_id: str, sessions: Set[str]) -> Optional[str]:
    """``session_id``, or the nearest of its compression ancestors in ``sessions``, else None."""
    if not sessions:
        return None
    if session_id in sessions:
        return session_id
    for ancestor in compression_ancestors(home, session_id):
        if ancestor in sessions:
            return ancestor
    return None


def watched_session(
    home: Path, session_id: str, store: Store, now: float, at: Optional[float] = None,
) -> Optional[str]:
    """``session_id``, or the nearest compression ancestor of it Conduit watched when a reply ended
    at ``at`` (default ``now``), else None."""
    return _nearest(home, session_id, store.watched_as_of(now if at is None else at, now))


def _may_push(platform: Any, home: Path) -> bool:
    """A cheap check on the agent thread: a ``mobile`` session always may push, any other only while
    Conduit watches some session on this profile. The send decides which, lineage included."""
    if platform in ALWAYS_PUSH or platform in ALWAYS_CHECKED:
        return True
    try:
        store, now = Store(home), time.time()
        # A watch an `unwatch` ended may still cover a reply that ended before it.
        return bool(store.watched(now)) or bool(store.quieted_since(now, now))
    except Exception:
        return False


def _capture_into(platform: Any, home: Path, now: float) -> Optional[Dict[Tuple[str, str], _Reply]]:
    """Where the agent thread keeps a finished reply until its turn ends, if anywhere."""
    if _may_push(platform, home):
        return _pending
    try:
        return _first_turns if Store(home).subscriptions(now) else None
    except Exception:
        return None


def _pushed_session(
    home: Path, platform: str, session_id: str, kind: str, now: float, at: Optional[float] = None,
) -> Optional[str]:
    """The session a push for ``session_id``, ended at ``at`` (default ``now``), names, or None when
    Conduit didn't watch it then, or ended its watch first (a ``mobile`` session too)."""
    at = now if at is None else at
    if platform in ALWAYS_PUSH:
        quiet = Store(home).quieted_since(at, now)
        if _nearest(home, session_id, quiet) is None:
            return session_id
        logger.info("conduit push: kind=%s skipped=unwatched", kind)
        return None
    watched = watched_session(home, session_id, Store(home), now, at)
    if watched is None:
        logger.info("conduit push: kind=%s skipped=unwatched", kind)
    return watched


def _send_reply(job: _Job) -> None:
    now = time.time()
    session_id = _pushed_session(job.home, job.platform, job.session_id, job.kind, now, job.at)
    if session_id is None:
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


def on_post_llm_call(
    session_id: Any = None, turn_id: Any = None, assistant_response: Any = None,
    platform: Any = None, **_: Any,
) -> None:
    """Remembers a finished reply until ``on_session_end`` says how the turn ended."""
    try:
        home = _hermes_home()
        now = time.time()
        replies = _capture_into(platform, home, now) if session_id else None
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
        if interrupted:
            return None
        platform = reply.platform if reply else platform
        home = reply.home if reply else _hermes_home()
        if not _may_push(platform, home):
            return None
        if failed:
            kind, text = "reply_failed", (reply.text if reply else "")
        elif reply is not None:
            kind, text = "reply", reply.text
        else:
            return None
        at = reply.at if reply else time.time()
        dispatcher.submit(_send_reply, _Job(kind, home, str(platform), key[0], key[1], text, at))
    except Exception as error:
        logger.warning("conduit push: on_session_end hook failed (%s)", type(error).__name__)
    return None


def _send_waiting(request_id: str) -> None:
    with _prompts_lock:
        prompt = _prompts.get(request_id)
    if prompt is None:
        return
    now = time.time()
    session_id = _pushed_session(prompt.home, prompt.platform, prompt.session_id, "waiting", now)
    # Answered while this push waited for a send thread, or for the lineage read: nothing to say.
    with _prompts_lock:
        still_open = _prompts.pop(request_id, None) is not None
    if session_id is None or not still_open:
        return
    push = sender.waiting_payload(session_id, request_id, session_title(prompt.home, session_id))
    sender.deliver(prompt.home, push, now=now)


def _may_queue(prompt: _Prompt, now: float) -> bool:
    """Whether a due prompt may take a place on the waiting lane, from one small read: its own session
    is watched, or, unless it came before any watch, the profile watches some session its lineage may
    reach (the send walks it). The lane's few places stay for prompts that may push."""
    if prompt.platform in ALWAYS_PUSH:
        return True
    try:
        watched = Store(prompt.home).watched(now)
    except Exception:
        return False
    return prompt.session_id in watched or (bool(watched) and not prompt.first)


def _prompt_due(request_id: str) -> None:
    with _prompts_lock:
        prompt = _prompts.get(request_id)
    if prompt is None:
        return
    queued = _may_queue(prompt, time.time())
    if not queued:
        logger.info("conduit push: kind=waiting skipped=unwatched")
    if not queued or not waiting_dispatcher.submit(_send_waiting, request_id):
        with _prompts_lock:
            _prompts.pop(request_id, None)


def on_human_input_request(
    request_id: Any = None, session_id: Any = None, platform: Any = None, **_: Any,
) -> None:
    """Remembers a prompt the run now waits on, and checks on it after the grace period."""
    try:
        home = _hermes_home()
        if not session_id or not request_id:
            return None
        now = time.time()
        # A cheap check before anything is scheduled: a device asked for `waiting`. The send decides
        # against the watches then, lineage included, so a first watch landing within the grace counts.
        store = Store(home)
        if not any(sender.wants(sub, "waiting") for sub in store.subscriptions(now)):
            return None
        first = platform not in ALWAYS_PUSH and not store.watched(now)
        key = str(request_id)
        with _prompts_lock:
            # Prompts that came before any watch give up their places first, and only to each other,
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
            _prompts[key] = _Prompt(str(platform), str(session_id), home, first)
        scheduler.call_later(key, WAITING_GRACE_SECONDS, _prompt_due, key)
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
    ctx.register_hook("post_llm_call", on_post_llm_call)
    ctx.register_hook("on_session_end", on_session_end)
    ctx.register_hook("on_human_input_request", on_human_input_request)
    ctx.register_hook("on_human_input_resolved", on_human_input_resolved)
