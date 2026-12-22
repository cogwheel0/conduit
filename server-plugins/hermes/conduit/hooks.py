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

Whether a reply pushes is decided against the watches read once as its turn ends, and a prompt's
against those read as it comes due; the send threads only walk the lineage against that set. So an
``unwatch`` (a voice call, whose replies are heard) or a ``watch`` landing while a push waits for a
send thread doesn't change it. A reply no watch covers then, or whose watches couldn't be read, is
looked at again for a few seconds: the first watch of a chat whose session its run created can only
follow the run.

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
from typing import Any, Callable, Dict, FrozenSet, Iterator, NamedTuple, Optional, Tuple

from . import sender
from .store import Store

logger = logging.getLogger(__name__)

ALWAYS_PUSH = ("mobile",)
# An API server turn's reply is always kept until the turn ends. Any other platform's is while Conduit
# watches some session, or else in `_first_turns`.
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
# How often, and how many times, a reply or due prompt is looked at again for a watch still on its way,
# or for a store that couldn't be read.
RECHECK_SECONDS = 1.0
RECHECKS = 5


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
    watched: FrozenSet[str] = frozenset()


class _Prompt(NamedTuple):
    platform: str
    session_id: str
    home: Path
    first: bool = False


_pending: Dict[Tuple[str, str], _Reply] = {}
_first_turns: Dict[Tuple[str, str], _Reply] = {}
_held: Dict[Tuple[str, str], _Job] = {}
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
    daemon thread serves every pending key; at most ``_PROMPTS_MAX`` prompts and ``_FIRST_TURNS_MAX``
    held replies are pending."""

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
    CLI or cron session. One Hermes doesn't say the source of passes: a first watch can come before
    its session's row, and an older Hermes has no ``created_source``."""
    path = Path(home) / "state.db"
    if not path.is_file():
        return True
    try:
        conn = sqlite3.connect(f"{path.as_uri()}?mode=ro", uri=True, timeout=LINEAGE_BUSY_TIMEOUT)
        try:
            try:
                row = conn.execute(
                    "SELECT source, created_source FROM sessions WHERE id = ?", (session_id,)).fetchone()
            except sqlite3.OperationalError:
                row = conn.execute("SELECT source, NULL FROM sessions WHERE id = ?", (session_id,)).fetchone()
        finally:
            conn.close()
    except Exception:
        return True
    source, created = row or (None, None)
    if source == "local":
        source = created
    return not source or source in CONDUIT_SOURCES


def watched_session(home: Path, session_id: str, watched: FrozenSet[str]) -> Optional[str]:
    """``session_id``, or the nearest compression ancestor of it in ``watched``, else None. A walk
    that can't reach the end reads as no watch, and so does a watch on a session of a kind Conduit
    doesn't use, stored before Hermes had its row or by an older plugin."""
    if not watched:
        return None
    found = session_id if session_id in watched else None
    if found is None:
        try:
            found = next((a for a in compression_ancestors(home, session_id) if a in watched), None)
        except Exception:
            return None
    return found if found is not None and conduit_uses(home, found) else None


def _watched(home: Path) -> Optional[FrozenSet[str]]:
    """The sessions Conduit watches now; None when the store can't be read."""
    try:
        return frozenset(Store(home).watched(time.time(), strict=True))
    except Exception:
        return None


def _wanted(home: Path, kind: Optional[str] = None) -> bool:
    """Whether a device is subscribed (to ``kind``), or may be: the store can't be read."""
    try:
        subs = Store(home).subscriptions(time.time(), strict=True)
    except Exception:
        return True
    return any(kind is None or sender.wants(sub, kind) for sub in subs)


def _capture_into(platform: Any, home: Path) -> Optional[Dict[Tuple[str, str], _Reply]]:
    """Where the agent thread keeps a finished reply until its turn ends, if anywhere: a cheap check,
    whose answer the turn's end and the send decide, lineage included."""
    if platform in ALWAYS_PUSH or platform in ALWAYS_CHECKED or _watched(home):
        return _pending
    return _first_turns if _wanted(home) else None


def _pushed_session(
    home: Path, platform: str, session_id: str, watched: FrozenSet[str],
) -> Optional[str]:
    """The session a push for ``session_id`` names, or None when ``watched`` (read when it was
    decided) doesn't cover it."""
    return session_id if platform in ALWAYS_PUSH else watched_session(home, session_id, watched)


def _log_unwatched(kind: str) -> None:
    logger.info("conduit push: kind=%s skipped=unwatched", kind)


def _send_reply(job: _Job) -> None:
    session_id = _pushed_session(job.home, job.platform, job.session_id, job.watched)
    if session_id is None:
        _hold(job)
    else:
        _deliver_reply(job, session_id)


def _deliver_reply(job: _Job, session_id: str) -> None:
    now = time.time()
    push = sender.reply_payload(
        job.kind, session_id, job.turn_id, session_title(job.home, session_id), job.text,
    )
    sender.deliver(job.home, push, now=now)


def _held_timer(key: Tuple[str, str]) -> str:
    return "reply:" + ":".join(key)


def _drop_held(match: Callable[[Tuple[str, str]], bool]) -> None:
    with _pending_lock:
        dropped = [key for key in _held if match(key)]
        for key in dropped:
            del _held[key]
    for key in dropped:
        scheduler.cancel(_held_timer(key))


def _hold(job: _Job) -> None:
    """Keeps a reply no watch covers for a watch still on its way. Few are kept, the newest."""
    if not _wanted(job.home, job.kind):
        _log_unwatched(job.kind)
        return
    key = (job.session_id, job.turn_id)
    with _pending_lock:
        oldest = list(_held)[: max(0, len(_held) + 1 - _FIRST_TURNS_MAX)]
        _held[key] = job
    _drop_held(lambda other: other in oldest and other != key)
    scheduler.call_later(_held_timer(key), RECHECK_SECONDS, _check_held, job, RECHECKS - 1)


def _check_held(job: _Job, left: int) -> None:
    key = (job.session_id, job.turn_id)
    session_id = watched_session(job.home, job.session_id, _watched(job.home) or frozenset())
    with _pending_lock:
        if _held.get(key) is not job:
            return
        if session_id is not None or left <= 0:
            del _held[key]
    if session_id is not None:
        dispatcher.submit(_deliver_reply, job, session_id)
    elif left <= 0:
        _log_unwatched(job.kind)
    else:
        scheduler.call_later(_held_timer(key), RECHECK_SECONDS, _check_held, job, left - 1)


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
        replies = _capture_into(platform, home) if session_id else None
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
        # The chat has moved on: a watch from here on is a later turn's.
        _drop_held(lambda held: held[0] == key[0])
        if interrupted:
            return None
        platform = reply.platform if reply else platform
        home = reply.home if reply else _hermes_home()
        if failed:
            kind, text = "reply_failed", (reply.text if reply else "")
        elif reply is not None:
            kind, text = "reply", reply.text
        else:
            return None
        always = platform in ALWAYS_PUSH
        watched = frozenset() if always else _watched(home) or frozenset()
        job = _Job(kind, home, str(platform), key[0], key[1], text, watched)
        if always or watched:
            dispatcher.submit(_send_reply, job)
        else:
            _hold(job)
    except Exception as error:
        logger.warning("conduit push: on_session_end hook failed (%s)", type(error).__name__)
    return None


def _send_waiting(request_id: str, watched: FrozenSet[str]) -> None:
    with _prompts_lock:
        prompt = _prompts.get(request_id)
    if prompt is None:
        return
    now = time.time()
    session_id = _pushed_session(prompt.home, prompt.platform, prompt.session_id, watched)
    if session_id is None:
        _log_unwatched("waiting")
    # Answered while this push waited for a send thread, or for the lineage read: nothing to say.
    with _prompts_lock:
        still_open = _prompts.pop(request_id, None) is not None
    if session_id is None or not still_open:
        return
    push = sender.waiting_payload(session_id, request_id, session_title(prompt.home, session_id))
    sender.deliver(prompt.home, push, now=now)


def _may_queue(prompt: _Prompt, watched: FrozenSet[str]) -> bool:
    """Whether a due prompt may take a place on the waiting lane, from the watches as it came due: the
    profile watches some session its lineage may reach (the send walks it). One that came before any
    watch is walked here: the lane's few places stay for prompts that may push."""
    if prompt.platform in ALWAYS_PUSH:
        return True
    if prompt.first:
        return watched_session(prompt.home, prompt.session_id, watched) is not None
    return bool(watched)


def _prompt_due(request_id: str, left: int = RECHECKS) -> None:
    with _prompts_lock:
        prompt = _prompts.get(request_id)
    if prompt is None:
        return
    watched = frozenset() if prompt.platform in ALWAYS_PUSH else _watched(prompt.home)
    queued = _may_queue(prompt, watched or frozenset())
    # The store can't be read, or the watch there was as the prompt opened ran out: a turn may be
    # renewing it now.
    if not queued and left > 0 and (watched is None or not (watched or prompt.first)):
        scheduler.call_later(request_id, RECHECK_SECONDS, _prompt_due, request_id, left - 1)
        return
    if not queued:
        _log_unwatched("waiting")
    if not queued or not waiting_dispatcher.submit(_send_waiting, request_id, watched):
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
        # A cheap check before anything is scheduled: a device asked for `waiting`. The send decides
        # against the watches then, lineage included, so a first watch landing within the grace counts.
        if not _wanted(home, "waiting"):
            return None
        first = platform not in ALWAYS_PUSH and _watched(home) == frozenset()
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
