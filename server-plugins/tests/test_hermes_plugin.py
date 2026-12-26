"""Tests for the Hermes `conduit` push plugin (server-plugins/hermes/conduit).

The Hermes modules the plugin imports are replaced by small stubs, the plugin
is loaded the way Hermes loads a directory plugin, and every push is captured
with an httpx mock transport and decrypted with the device's test keys.
"""

import asyncio
import importlib
import importlib.util
import json
import logging
import os
import sqlite3
import stat
import subprocess
import sys
import threading
import time
import types
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, Optional

import httpx
import pytest
import yaml
from cryptography.hazmat.primitives.asymmetric import ec

from conduit_webpush import webpush as wp

HERMES_DIR = Path(__file__).resolve().parents[1] / "hermes"
PLUGIN_DIR = HERMES_DIR / "conduit"
PACKAGE = "hermes_plugins_under_test.conduit"
GOOD_KEY = "k" * 32


# -- Hermes stubs -------------------------------------------------------------

class Platform:
    def __init__(self, value: str) -> None:
        self.value = value

    def __eq__(self, other: object) -> bool:
        return isinstance(other, Platform) and other.value == self.value

    def __hash__(self) -> int:
        return hash(self.value)


Platform.API_SERVER = Platform("api_server")


@dataclass
class PlatformConfig:
    enabled: bool = False
    extra: Dict[str, Any] = field(default_factory=dict)
    home_channel: Any = None
    gateway_restart_notification: bool = True


@dataclass
class SendResult:
    success: bool
    message_id: Optional[str] = None
    error: Optional[str] = None


class BasePlatformAdapter:
    gateway_runner = None

    def __init__(self, config: PlatformConfig, platform: Platform) -> None:
        self.config = config
        self.platform = platform
        self._running = False

    def _mark_connected(self) -> None:
        self._running = True

    def _mark_disconnected(self) -> None:
        self._running = False


class _Router:
    def __init__(self) -> None:
        self.routes: Dict[tuple, Any] = {}

    def _route(self, method: str, path: str):
        def decorate(fn):
            self.routes[(method, path)] = fn
            return fn
        return decorate

    def get(self, path: str):
        return self._route("GET", path)

    def post(self, path: str):
        return self._route("POST", path)


class _JSONResponse:
    def __init__(self, content: Any, status_code: int = 200) -> None:
        self.content = content
        self.status_code = status_code


class Hermes:
    """State behind the stubbed Hermes modules."""

    def __init__(self, home: Path) -> None:
        self.home = home
        self.secrets: Dict[str, str] = {}
        self.jobs: Dict[str, Dict[str, Any]] = {}
        self.profiles: Dict[str, Path] = {}

    def modules(self, *, gateway: bool = True) -> Dict[str, types.ModuleType]:
        def module(name: str, **attrs: Any) -> types.ModuleType:
            mod = types.ModuleType(name)
            mod.__dict__.update(attrs)
            return mod

        def validate_profile_name(name: str) -> None:
            if not name.replace("-", "").replace("_", "").isalnum():
                raise ValueError(name)

        mods = {
            "hermes_constants": module("hermes_constants", get_hermes_home=lambda: self.home),
            "cron": module("cron", __path__=[]),
            "cron.jobs": module("cron.jobs", get_job=lambda job_id: self.jobs.get(job_id)),
            "hermes_cli": module("hermes_cli", __path__=[]),
            "hermes_cli.profiles": module(
                "hermes_cli.profiles",
                validate_profile_name=validate_profile_name,
                profile_exists=lambda name: name in self.profiles,
                get_profile_dir=lambda name: self.profiles[name],
            ),
            "fastapi": module("fastapi", APIRouter=_Router, Request=object),
            "fastapi.responses": module("fastapi.responses", JSONResponse=_JSONResponse),
        }
        if gateway:
            mods.update({
                "gateway": module("gateway", __path__=[]),
                "gateway.config": module("gateway.config", Platform=Platform, PlatformConfig=PlatformConfig),
                "gateway.platforms": module("gateway.platforms", __path__=[]),
                "gateway.platforms.base": module(
                    "gateway.platforms.base", BasePlatformAdapter=BasePlatformAdapter, SendResult=SendResult),
                "gateway.platforms._shared": module(
                    "gateway.platforms._shared",
                    get_scoped_secret=lambda name, default=None: self.secrets.get(name, default)),
            })
        return mods


def _evict(prefix: str) -> None:
    for name in list(sys.modules):
        if name == prefix or name.startswith(prefix + "."):
            del sys.modules[name]


def load_package(name: str = PACKAGE) -> types.ModuleType:
    """Imports the plugin like ``hermes_cli.plugins_loader._load_directory_module``."""
    _evict(name)
    parent = name.rpartition(".")[0]
    if parent and parent not in sys.modules:
        namespace = types.ModuleType(parent)
        namespace.__path__ = []
        sys.modules[parent] = namespace
    spec = importlib.util.spec_from_file_location(
        name, PLUGIN_DIR / "__init__.py", submodule_search_locations=[str(PLUGIN_DIR)])
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


class Relay:
    """Captures pushes; answers ``status`` (per endpoint, or the default)."""

    def __init__(self) -> None:
        self.requests = []
        self.status = 201
        self.by_endpoint: Dict[str, int] = {}
        self.fail = False
        self.retry_after: Dict[str, str] = {}  # endpoint -> its Retry-After
        self.meanwhile: Dict[str, Any] = {}  # endpoint -> what happens while it answers

    def handler(self, request: httpx.Request) -> httpx.Response:
        if self.fail:
            raise httpx.ConnectError("unreachable", request=request)
        self.requests.append(request)
        meanwhile = self.meanwhile.pop(str(request.url), None)
        if meanwhile is not None:
            meanwhile()
        url = str(request.url)
        headers = {"Retry-After": self.retry_after[url]} if url in self.retry_after else {}
        return httpx.Response(self.by_endpoint.get(url, self.status), headers=headers)


class Device:
    def __init__(self, name: str, events: Optional[list] = None) -> None:
        key = ec.generate_private_key(ec.SECP256R1())
        self.private = wp.private_bytes(key)
        self.public = wp.public_bytes_of(key)
        self.auth = os.urandom(16)
        self.sid = wp.b64u_encode(os.urandom(16))
        self.did = f"did-{name}"
        self.endpoint = f"https://relay.example/v1/push/{name}"
        self.events = events

    def sub(self, **overrides: Any) -> Dict[str, Any]:
        sub = {
            "sid": self.sid, "did": self.did, "endpoint": self.endpoint,
            "p256dh": wp.b64u_encode(self.public), "auth": wp.b64u_encode(self.auth),
            "label": "Test phone", "platform": "ios", "proto": 1,
        }
        if self.events is not None:
            sub["events"] = self.events
        sub.update(overrides)
        return sub

    def open(self, request: httpx.Request) -> Dict[str, Any]:
        return json.loads(wp.decrypt(request.content, self.private, self.auth))


@dataclass
class Env:
    hermes: Hermes
    home: Path
    relay: Relay
    plugin: types.ModuleType
    ops: types.ModuleType
    store: types.ModuleType
    sender: types.ModuleType
    hooks: types.ModuleType
    adapter: types.ModuleType

    def op(self, request: Dict[str, Any], now: Optional[float] = None) -> Dict[str, Any]:
        return self.ops.handle(request, self.home, now=now)

    def subscribe(self, device: Device, now: Optional[float] = None) -> None:
        assert self.op({"op": "subscribe", "sub": device.sub()}, now=now) == {"ok": True}

    def pushes_for(self, device: Device):
        return [r for r in self.relay.requests if str(r.url) == device.endpoint]


@pytest.fixture
def env(tmp_path, monkeypatch):
    home = tmp_path / "home"
    home.mkdir()
    hermes = Hermes(home)
    for name, module in hermes.modules().items():
        monkeypatch.setitem(sys.modules, name, module)
    plugin = load_package()
    mods = {name: importlib.import_module(f"{PACKAGE}.{name}")
            for name in ("ops", "store", "sender", "hooks", "adapter")}
    relay = Relay()
    monkeypatch.setattr(mods["sender"], "HTTP_TRANSPORT", httpx.MockTransport(relay.handler))
    yield Env(hermes=hermes, home=home, relay=relay, plugin=plugin, **mods)
    _evict(PACKAGE)


def run(coro):
    return asyncio.run(coro)


# -- ops -----------------------------------------------------------------------

def test_hello(env):
    assert env.op({"op": "hello"}) == {"ok": True, "plugin": "conduit", "version": "1.2.3", "proto": 1}


def test_unknown_and_malformed_requests(env):
    assert env.op({"op": "nope"}) == {"ok": False, "error": "unknown_op"}
    assert env.ops.handle(["op"], env.home) == {"ok": False, "error": "invalid_request"}
    assert env.op({}) == {"ok": False, "error": "unknown_op"}


def _bad_point() -> str:
    return wp.b64u_encode(b"\x04" + b"\x00" * 64)


@pytest.mark.parametrize("overrides,error", [
    ({"p256dh": wp.b64u_encode(b"\x04" + os.urandom(63))}, "invalid_p256dh"),
    ({"p256dh": "not base64!"}, "invalid_p256dh"),
    ({"p256dh": _bad_point()}, "invalid_p256dh"),
    ({"auth": wp.b64u_encode(os.urandom(15))}, "invalid_auth"),
    ({"auth": wp.b64u_encode(os.urandom(17))}, "invalid_auth"),
    ({"endpoint": "http://relay.example/v1/push/x"}, "invalid_endpoint"),
    ({"endpoint": "https://user:pw@relay.example/v1/push/x"}, "invalid_endpoint"),
    ({"endpoint": "https:///nohost"}, "invalid_endpoint"),
    ({"endpoint": "https://relay.example/" + "a" * 2100}, "invalid_endpoint"),
    ({"sid": wp.b64u_encode(os.urandom(15))}, "invalid_sid"),
    ({"sid": "A" * 21 + "!"}, "invalid_sid"),
    ({"sid": None}, "invalid_sid"),
    ({"did": ""}, "invalid_did"),
    ({"did": "has space"}, "invalid_did"),
    ({"proto": 2}, "unsupported_proto"),
    ({"events": "reply"}, "invalid_events"),
])
def test_subscribe_validation(env, overrides, error):
    response = env.op({"op": "subscribe", "sub": Device("a").sub(**overrides)})
    assert response == {"ok": False, "error": error}
    assert env.op({"op": "list"}) == {"ok": True, "sids": []}


def test_subscribe_stores_a_clean_record(env):
    device = Device("a")
    sub = device.sub(events=["reply", "cron", "channel", "reply"], label="L" * 100, extra="dropped")
    assert env.op({"op": "subscribe", "sub": sub}, now=1000) == {"ok": True}
    [stored] = env.store.Store(env.home).subscriptions(now=1000)
    assert stored["events"] == ["reply", "cron"]
    assert len(stored["label"]) == 64
    assert stored["seen"] == 1000
    assert "extra" not in stored
    assert set(stored) == {"sid", "did", "endpoint", "p256dh", "auth", "events", "label", "platform", "proto", "seen"}


def test_subscribe_replaces_same_sid_and_same_did(env):
    first = Device("a")
    env.subscribe(first, now=100)
    env.op({"op": "subscribe", "sub": first.sub(label="renamed")}, now=200)
    subs = env.store.Store(env.home).subscriptions(now=200)
    assert [(s["sid"], s["label"], s["seen"]) for s in subs] == [(first.sid, "renamed", 200)]

    reinstalled = Device("a")  # same did, new keys and sid
    env.subscribe(reinstalled, now=300)
    assert env.op({"op": "list"}, now=300)["sids"] == [reinstalled.sid]


def test_list_never_returns_secrets(env):
    device = Device("a")
    env.subscribe(device)
    response = env.op({"op": "list"})
    assert response == {"ok": True, "sids": [device.sid]}
    text = json.dumps(response)
    for secret in (device.endpoint, device.sub()["p256dh"], device.sub()["auth"]):
        assert secret not in text


def test_unsubscribe(env):
    device = Device("a")
    env.subscribe(device)
    assert env.op({"op": "unsubscribe", "sid": device.sid}) == {"ok": True, "removed": True}
    assert env.op({"op": "unsubscribe", "sid": device.sid}) == {"ok": True, "removed": False}
    assert env.op({"op": "unsubscribe", "sid": "short"}) == {"ok": False, "error": "invalid_sid"}
    assert env.op({"op": "list"})["sids"] == []


def test_watch_ttl_is_capped_and_validated(env):
    assert env.op({"op": "watch", "session_id": "s1", "ttl": 10 ** 9}, now=1000) == {
        "ok": True, "expires": 1000 + 21600}
    assert env.op({"op": "watch", "session_id": "s2"}, now=1000)["expires"] == 1000 + 3600
    for ttl in (0, -5, "60", True, 1.5):
        assert env.op({"op": "watch", "session_id": "s1", "ttl": ttl}) == {"ok": False, "error": "invalid_ttl"}
    for session_id in ("", None, "a b", "x" * 257):
        assert env.op({"op": "watch", "session_id": session_id}) == {"ok": False, "error": "invalid_session_id"}
    store = env.store.Store(env.home)
    assert store.is_watched("s1", now=1000 + 21599)
    assert not store.is_watched("s1", now=1000 + 21601)
    assert not store.is_watched("never", now=1000)


def test_watch_reports_the_expiry_it_kept(env):
    assert env.op({"op": "watch", "session_id": "s", "ttl": 3600}, now=1000)["expires"] == 4600
    # A shorter refresh never brings a watch forward, and says so.
    assert env.op({"op": "watch", "session_id": "s", "ttl": 10}, now=1000)["expires"] == 4600
    assert env.store.Store(env.home).is_watched("s", now=4599)


def test_watch_at_the_limit_keeps_the_session_it_was_asked_for(env):
    limit = env.store.MAX_WATCHES
    directory = env.home / "conduit_push"
    directory.mkdir()
    later = {f"w{index}": 1000 + 21600 for index in range(limit)}
    (directory / "watches.json").write_text(json.dumps({"v": 1, "watches": later}))
    store = env.store.Store(env.home)
    assert store.watch("new", 60, now=1000) == 1060
    assert store.is_watched("new", now=1000)
    assert len(store._watches(1000)) == limit


def test_test_push_is_sent_synchronously_and_decrypts(env):
    device = Device("a")
    other = Device("b")
    env.subscribe(device)
    env.subscribe(other)
    response = env.op({"op": "test", "sid": device.sid, "nonce": "n0nce-1"})
    assert response == {"ok": True, "push_status": 201}
    [request] = env.relay.requests
    assert str(request.url) == device.endpoint
    payload = device.open(request)
    assert payload["k"] == "test"
    assert payload["src"] == "hermes"
    assert payload["dk"] == "test:n0nce-1"
    assert payload["n"] == "n0nce-1"
    assert payload["v"] == 1
    assert "g" not in payload
    assert len(request.content) in (598, 1110, 2134)
    assert request.headers["Content-Encoding"] == "aes128gcm"
    assert request.headers["Content-Type"] == "application/octet-stream"
    assert request.headers["TTL"] == "300"
    assert request.headers["Urgency"] == "high"
    assert request.headers["Topic"] == wp.topic(device.auth, "test:n0nce-1")


def test_test_push_errors(env):
    device = Device("a")
    assert env.op({"op": "test", "sid": device.sid, "nonce": "n"}) == {"ok": False, "error": "unknown_sid"}
    env.subscribe(device)
    for nonce in ("", None, "bad nonce", "x" * 65):
        assert env.op({"op": "test", "sid": device.sid, "nonce": nonce}) == {"ok": False, "error": "invalid_nonce"}
    env.relay.fail = True
    assert env.op({"op": "test", "sid": device.sid, "nonce": "n"}) == {"ok": True, "push_status": 0}


@pytest.mark.parametrize("status", [404, 410])
def test_dead_endpoint_is_pruned(env, status):
    device = Device("a")
    env.subscribe(device)
    env.relay.status = status
    assert env.op({"op": "test", "sid": device.sid, "nonce": "n"}) == {"ok": True, "push_status": status}
    assert env.op({"op": "list"})["sids"] == []


def test_dead_endpoint_does_not_prune_a_refreshed_subscription(env):
    device, other = Device("a"), Device("b")
    env.subscribe(device)
    env.subscribe(other)
    old_endpoint = device.endpoint
    env.relay.by_endpoint[old_endpoint] = 410
    env.relay.by_endpoint[other.endpoint] = 404
    # The push token changed: the app re-registers with the same sid and a new
    # endpoint while the old endpoint is still answering 410.
    device.endpoint = "https://relay.example/v1/push/a-renewed"
    env.relay.meanwhile[old_endpoint] = lambda: env.subscribe(device)
    _turn(env)
    [stored] = env.store.Store(env.home).subscriptions()
    assert (stored["sid"], stored["endpoint"]) == (device.sid, device.endpoint)


def test_other_failures_keep_the_subscription(env):
    device = Device("a")
    env.subscribe(device)
    for status in (413, 429, 500, 503):
        env.relay.status = status
        assert env.op({"op": "test", "sid": device.sid, "nonce": "n"})["push_status"] == status
    assert env.op({"op": "list"})["sids"] == [device.sid]


def test_ops_never_raise(env, monkeypatch):
    def boom(*_args, **_kwargs):
        raise RuntimeError("disk on fire")

    monkeypatch.setattr(env.store.Store, "sids", boom)
    assert env.op({"op": "list"}) == {"ok": False, "error": "internal"}


# -- store ---------------------------------------------------------------------

def test_store_files_are_private(env):
    env.subscribe(Device("a"))
    env.op({"op": "watch", "session_id": "s1", "ttl": 60})
    directory = env.home / "conduit_push"
    assert stat.S_IMODE(directory.stat().st_mode) == 0o700
    for name in ("subscriptions.json", "watches.json"):
        assert stat.S_IMODE((directory / name).stat().st_mode) == 0o600


def test_store_write_is_atomic(env, monkeypatch):
    device = Device("a")
    env.subscribe(device)
    path = env.home / "conduit_push" / "subscriptions.json"
    before = path.read_bytes()
    real_dump = json.dump

    def torn_dump(obj, handle, **kwargs):
        handle.write("{\"v\": 1, \"subs\": [")
        raise OSError("disk full")

    monkeypatch.setattr(json, "dump", torn_dump)
    with pytest.raises(OSError):
        env.store.Store(env.home).subscribe(Device("b").sub())
    monkeypatch.setattr(json, "dump", real_dump)
    assert path.read_bytes() == before
    assert sorted(p.name for p in path.parent.iterdir()) == [".lock", "subscriptions.json"]


def test_store_concurrent_writers_lose_nothing(env):
    devices = [Device(str(i)) for i in range(8)]
    errors = []

    def subscribe(device):
        try:
            env.subscribe(device)
        except Exception as error:  # pragma: no cover - reported below
            errors.append(error)

    threads = [threading.Thread(target=subscribe, args=(d,)) for d in devices]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert not errors
    assert sorted(env.op({"op": "list"})["sids"]) == sorted(d.sid for d in devices)


def test_store_caps_at_ten_evicting_the_oldest(env):
    devices = [Device(str(i)) for i in range(12)]
    for index, device in enumerate(devices):
        env.subscribe(device, now=1000 + index)
    sids = env.op({"op": "list"}, now=2000)["sids"]
    assert len(sids) == 10
    assert set(sids) == {d.sid for d in devices[2:]}


def test_store_keeps_the_subscription_it_just_accepted_on_a_tie(env):
    devices = [Device(str(i)) for i in range(11)]
    for device in devices:
        env.subscribe(device, now=1000)  # all in the same second
    sids = env.op({"op": "list"}, now=1000)["sids"]
    assert len(sids) == 10
    assert devices[-1].sid in sids


def test_store_expires_after_thirty_days(env):
    old, fresh = Device("old"), Device("fresh")
    day = 86400
    env.subscribe(old, now=0)
    env.subscribe(fresh, now=29 * day)
    assert set(env.op({"op": "list"}, now=30 * day)["sids"]) == {old.sid, fresh.sid}
    assert env.op({"op": "list"}, now=30 * day + 1)["sids"] == [fresh.sid]
    env.op({"op": "watch", "session_id": "s", "ttl": 60}, now=30 * day + 1)
    env.subscribe(Device("third"), now=30 * day + 2)
    raw = json.loads((env.home / "conduit_push" / "subscriptions.json").read_text())
    assert old.sid not in {s["sid"] for s in raw["subs"]}


def test_store_survives_a_corrupt_file(env):
    directory = env.home / "conduit_push"
    directory.mkdir()
    (directory / "subscriptions.json").write_text("{not json")
    assert env.op({"op": "list"}) == {"ok": True, "sids": []}
    env.subscribe(Device("a"))
    assert len(env.op({"op": "list"})["sids"]) == 1


# -- reply hooks -----------------------------------------------------------------

def _turn(env, *, platform="mobile", session="sess-1", turn="sess-1:task:abcd", text="**Done.** Here it is.",
          failed=False, interrupted=False, post=True):
    if post:
        env.hooks.on_post_llm_call(
            session_id=session, task_id="task", turn_id=turn, user_message="hi",
            assistant_response=text, conversation_history=[], model="m", platform=platform,
            telemetry_schema_version=1)
    env.hooks.on_session_end(
        session_id=session, task_id="task", turn_id=turn, completed=not failed, failed=failed,
        interrupted=interrupted, turn_exit_reason="done", model="m", platform=platform)
    env.hooks.dispatcher.join()


def _make_state_db(home: Path, session: str, title: str) -> None:
    conn = sqlite3.connect(home / "state.db")
    conn.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT)")
    conn.execute("INSERT INTO sessions VALUES (?, ?)", (session, title))
    conn.commit()
    conn.close()


def test_mobile_reply_pushes_to_every_device(env):
    phone, tablet = Device("phone"), Device("tablet")
    env.subscribe(phone)
    env.subscribe(tablet)
    _make_state_db(env.home, "sess-1", "Trip ideas")
    _turn(env)
    assert len(env.relay.requests) == 2
    for device in (phone, tablet):
        [request] = env.pushes_for(device)
        payload = device.open(request)
        assert payload["k"] == "reply"
        assert payload["src"] == "hermes"
        assert payload["ids"] == {"session": "sess-1", "turn": "sess-1:task:abcd"}
        assert payload["t"] == "Trip ideas"
        assert payload["b"] == "Done. Here it is."
        assert payload["dk"] == "hermes:sess-1:sess-1:task:abcd"
        assert payload["g"] == "hermes:sess-1"
        assert request.headers["TTL"] == "86400"
        assert request.headers["Urgency"] == "high"
        assert request.headers["Topic"] == wp.topic(device.auth, payload["dk"])


def test_reply_without_a_title_has_an_empty_title(env):
    device = Device("a")
    env.subscribe(device)
    _turn(env)
    assert device.open(env.relay.requests[0])["t"] == ""


def test_failed_turn_pushes_reply_failed(env):
    device = Device("a")
    env.subscribe(device)
    _turn(env, failed=True, text="The provider returned an error.")
    payload = device.open(env.relay.requests[0])
    assert payload["k"] == "reply_failed"
    assert payload["b"] == "The provider returned an error."
    assert payload["dk"] == "hermes:sess-1:sess-1:task:abcd"
    env.relay.requests.clear()
    _turn(env, failed=True, post=False, turn="t2")
    payload = device.open(env.relay.requests[0])
    assert (payload["k"], payload["b"], payload["dk"]) == ("reply_failed", "", "hermes:sess-1:t2")


@pytest.mark.parametrize("text,body", [
    ("<think>private reasoning", ""),
    ("**Done.** <think>the plan", "Done."),
    ("<think>plan</think>**Done.** Here it is.", "Done. Here it is."),
    ("<details><summary>Tool</summary><details>inner</details>secret</details>Visible", "Visible"),
    ("<|BEGIN_OF_THOUGHT|>plan<|END_OF_THOUGHT|>**Done.**", "Done."),
], ids=["open", "open_after_the_answer", "closed", "nested", "uppercase_thought_markers"])
@pytest.mark.parametrize("failed", [False, True], ids=["reply", "reply_failed"])
def test_reply_preview_drops_reasoning_left_open_or_nested(env, text, body, failed):
    device = Device("a")
    env.subscribe(device)
    _turn(env, text=text, failed=failed)
    assert device.open(env.relay.requests[0])["b"] == body
    assert env.sender.cron_payload("j1", "1", "Brief", text)["b"] == body


def test_reply_preview_reads_only_the_start_of_a_huge_reply(env):
    start = time.perf_counter()
    payload = env.sender.reply_payload("reply", "s", "t", "", "<think " * (1_000_000 // 7))
    assert time.perf_counter() - start < 0.25
    assert len(payload["b"]) <= 200
    cut_open = "Answer first. <think>" + "secret reasoning " * 400 + "</think> More."
    assert env.sender.reply_payload("reply", "s", "t", "", cut_open)["b"] == "Answer first.…"


def test_interrupted_turn_does_not_push(env):
    env.subscribe(Device("a"))
    _turn(env, interrupted=True)
    _turn(env, interrupted=True, failed=True)
    assert env.relay.requests == []


def test_session_boundary_is_not_a_turn_end(env):
    env.subscribe(Device("a"))
    env.hooks.on_post_llm_call(session_id="s", turn_id="t", assistant_response="hi", platform="mobile")
    env.hooks.on_session_end(session_id="s", platform="mobile")  # /new or close: no turn kwargs
    env.hooks.dispatcher.join()
    assert env.relay.requests == []
    env.hooks.on_session_end(session_id="s", turn_id="t", failed=False, interrupted=False, platform="mobile")
    env.hooks.dispatcher.join()
    assert len(env.relay.requests) == 1


def test_api_server_reply_pushes_only_while_watched(env):
    device = Device("a")
    env.subscribe(device)
    _turn(env, platform="api_server", session="api-1")
    assert env.relay.requests == []
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-1")
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-1"
    env.relay.requests.clear()
    _turn(env, platform="api_server", session="someone-else")
    assert env.relay.requests == []


def _make_lineage_db(home: Path, rows, *, created_source: bool = True) -> None:
    """``state.db`` with Hermes's lineage and recency columns: rows of ``(id, parent, end_reason,
    model_config)``, and optionally a dict of ``started_at``, ``ended_at``, ``last_activity_at`` and
    ``messages`` (their timestamps) and ``created_source``. By default each row starts after the one
    before it, and a row with an ``end_reason`` has ended. Without ``created_source`` the store is a
    Hermes 0.21.x one, from before that column."""
    conn = sqlite3.connect(home / "state.db")
    conn.execute(
        "CREATE TABLE sessions (id TEXT PRIMARY KEY, title TEXT, source TEXT, model_config TEXT,"
        " parent_session_id TEXT, end_reason TEXT, started_at REAL, ended_at REAL,"
        " last_activity_at REAL" + (", created_source TEXT" if created_source else "") + ")")
    conn.execute("CREATE TABLE messages (id INTEGER PRIMARY KEY, session_id TEXT, timestamp REAL)")
    for index, (sid, parent, end_reason, model_config, *more) in enumerate(rows):
        times = more[0] if more else {}
        started = times.get("started_at", 1_760_000_000.0 + index)
        ended = times.get("ended_at", started + 0.5 if end_reason else None)
        values = (sid, f"Title of {sid}", model_config, parent, end_reason, started, ended,
                  times.get("last_activity_at"))
        if created_source:
            values += (times.get("created_source"),)
        conn.execute(f"INSERT INTO sessions VALUES (?, ?, 'api_server', {', '.join('?' * (len(values) - 2))})",
                     values)
        for stamp in times.get("messages", ()):
            conn.execute("INSERT INTO messages (session_id, timestamp) VALUES (?, ?)", (sid, stamp))
    conn.commit()
    conn.close()


def _compressed_chain(length: int):
    """``api-0`` compressed into ``api-1``, ``api-1`` into ``api-2``, and so on."""
    return [(f"api-{i}", f"api-{i - 1}" if i else None, "compression" if i < length - 1 else None, None)
            for i in range(length)]


def test_api_server_reply_in_a_compression_child_pushes_as_the_watched_chat(env):
    # Hermes moves a compressed chat to a new session mid-turn; Conduit watched the one it asked for.
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(3))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-2", turn="api-2:task:t1")
    [request] = env.relay.requests
    payload = device.open(request)
    assert payload["ids"]["session"] == "api-0"
    assert payload["g"] == "hermes:api-0"
    assert payload["t"] == "Title of api-0"


def test_api_server_reply_in_a_child_of_an_unwatched_chat_pushes_nothing_and_logs(env, later, caplog):
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, _compressed_chain(2))
    caplog.set_level(logging.INFO)
    _turn(env, platform="api_server", session="api-1")
    later.run_out(env)
    assert env.relay.requests == []
    assert "conduit push: kind=reply skipped=unwatched" in caplog.text
    assert "api-1" not in caplog.text


# -- a turn keeps the watches it began with ------------------------------------

def _begins(env, *, platform="api_server", session="api-1", turn="t1", text="hi", history=()):
    """A turn begins, as Hermes says it. What a hook returns goes into the prompt."""
    assert env.hooks.on_pre_llm_call(
        session_id=session, task_id="task", turn_id=turn, user_message=text,
        conversation_history=list(history), is_first_turn=not history, model="m", platform=platform,
        parent_session_id="", sender_id="", telemetry_schema_version=1) is None


@pytest.mark.parametrize("platform", ["api_server", "desktop", "local"])
@pytest.mark.parametrize("failed", [False, True])
def test_a_call_leaves_the_push_of_a_reply_already_running_and_none_of_its_own(env, platform, failed):
    phone, tablet = Device("phone"), Device("tablet")
    env.subscribe(phone)
    env.subscribe(tablet)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _begins(env, platform=platform, turn="typed")
    # A call on the other device speaks: its turn waits behind this one.
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ended"] == 1
    _turn(env, platform=platform, session="api-1", turn="typed", failed=failed)
    assert len(env.pushes_for(phone)) == len(env.pushes_for(tablet)) == 1
    assert phone.open(env.pushes_for(phone)[0])["k"] == ("reply_failed" if failed else "reply")
    _begins(env, platform=platform, turn="spoken")
    _turn(env, platform=platform, session="api-1", turn="spoken")
    assert len(env.relay.requests) == 2
    assert env.hooks._running == {}


def test_a_reply_keeps_its_first_watch_through_a_compression_in_mid_turn(env):
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(2))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _begins(env, session="api-0")
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ended"] == 1
    _turn(env, platform="api_server", session="api-1", turn="t1")
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-0"


def test_what_another_chat_was_watched_for_as_a_turn_began_is_not_its_own(env, later):
    env.subscribe(Device("a", events=["reply", "waiting"]))
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _begins(env, session="api-2", turn="t2")
    _ask(env, platform="api_server", session="api-2")
    _turn(env, platform="api_server", session="api-2", turn="t2")
    later.run_out(env)
    assert env.relay.requests == []


def test_a_first_watch_that_lands_after_the_turn_began_still_counts(env):
    device = Device("a")
    env.subscribe(device)
    _begins(env)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-1", turn="t1")
    assert len(env.pushes_for(device)) == 1


@pytest.mark.parametrize("compressed", [False, True])
def test_a_question_of_a_reply_already_running_is_pushed_after_a_call_began(env, later, compressed):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(2))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _begins(env, session="api-0")
    assert env.op({"op": "unwatch", "session_id": "api-0"})["ended"] == 1
    _ask(env, platform="api_server", session="api-1" if compressed else "api-0")
    later.run_due(env)
    [request] = env.pushes_for(device)
    assert device.open(request)["ids"]["session"] == "api-0"


@pytest.mark.parametrize("status", [429, 503, 0])
@pytest.mark.parametrize("ends", ["before", "between"])
def test_a_question_of_a_reply_already_running_is_sent_again_after_a_call_began(env, later, status, ends):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _begins(env)
    if ends == "before":
        assert env.op({"op": "unwatch", "session_id": "api-1"})["ended"] == 1
    env.relay.fail = status == 0
    env.relay.status = status
    _ask(env, platform="api_server", session="api-1")
    later.run_due(env)
    tried = len(env.relay.requests)
    if ends == "between":
        assert env.op({"op": "unwatch", "session_id": "api-1"})["ended"] == 1
    env.relay.fail = False
    env.relay.status = 201
    later.run_due(env)
    assert len(env.relay.requests) == tried + 1
    assert device.open(env.relay.requests[-1])["ids"]["session"] == "api-1"
    assert (later.pending, env.hooks._prompts) == ({}, {})


def test_tries_after_a_call_began_end_with_the_answer_and_with_the_turn(env, later):
    env.subscribe(Device("wants", events=["waiting"]))
    env.relay.status = 503
    for end in (lambda: _answer(env), lambda: _turn(
            env, platform="api_server", session="api-1", turn="t1", interrupted=True)):
        assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
        _begins(env)
        assert env.op({"op": "unwatch", "session_id": "api-1"})["ended"] == 1
        _ask(env, platform="api_server", session="api-1")
        later.run_due(env)
        tried = len(env.relay.requests)
        end()
        later.run_out(env)
        assert len(env.relay.requests) == tried
        env.hooks._running.clear()
    assert tried == 2


@pytest.mark.parametrize("asked", ["before", "after"])
def test_a_question_of_a_calls_own_turn_stays_quiet(env, later, asked):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.status = 503
    if asked == "before":
        assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
        assert env.op({"op": "unwatch", "session_id": "api-1"})["ended"] == 1
    _begins(env)
    if asked == "after":
        # Another device writes in the chat, and the call speaks again.
        assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _ask(env, platform="api_server", session="api-1")
    later.run_due(env)
    assert len(env.relay.requests) == (asked == "after")
    env.relay.status = 201
    env.op({"op": "unwatch", "session_id": "api-1"})
    later.run_out(env)
    assert len(env.relay.requests) == (asked == "after")


def test_an_interrupted_reply_pushes_nothing_whatever_was_watched_as_it_began(env):
    env.subscribe(Device("a"))
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _begins(env)
    _turn(env, platform="api_server", session="api-1", turn="t1", interrupted=True)
    assert env.relay.requests == []
    assert env.hooks._running == {}


def test_turns_that_never_end_leave_nothing_behind(env, monkeypatch):
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 21600})["ok"]
    for index in range(env.hooks._PENDING_MAX + 5):
        _begins(env, turn=f"t{index}")
    assert len(env.hooks._running) == env.hooks._PENDING_MAX
    assert "t0" not in env.hooks._running
    later = time.time() + env.store.MAX_WATCH_TTL + 1
    monkeypatch.setattr(env.hooks, "time", types.SimpleNamespace(time=lambda: later, monotonic=time.monotonic))
    env.store.Store(env.home).watch("api-1", 600, now=later)
    _begins(env, turn="new")
    assert list(env.hooks._running) == ["new"]


def test_a_turn_with_nothing_watched_and_a_mobile_one_are_not_kept(env):
    _begins(env)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _begins(env, platform="mobile", turn="t2")
    assert env.hooks._running == {}


@pytest.mark.parametrize("broken", [False, True])
def test_the_prompt_and_the_history_are_neither_kept_nor_logged(env, monkeypatch, caplog, broken):
    caplog.set_level(logging.DEBUG)
    env.subscribe(Device("a"))
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    if broken:
        def fails():
            raise RuntimeError("heron nest at the weir")
        monkeypatch.setattr(env.hooks, "_hermes_home", fails)
    _begins(env, text="heron nest at the weir", history=[{"role": "user", "content": "otter holt below the mill"}])
    assert (env.hooks._running == {}) == broken
    kept = repr(env.hooks._running) + repr(env.hooks._pending) + "".join(
        path.read_text() for path in env.home.rglob("*") if path.is_file())
    for word in ("heron", "otter"):
        assert word not in kept
        assert word not in caplog.text
    assert ("pre_llm_call hook failed (RuntimeError)" in caplog.text) == broken


@pytest.mark.parametrize("state", ["missing", "older"])
def test_api_server_reply_without_lineage_columns_behaves_as_before(env, state):
    env.subscribe(Device("a"))
    if state == "older":
        _make_state_db(env.home, "api-1", "No lineage here")
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-1")
    assert env.relay.requests == []


def test_lineage_lookup_stops_after_its_hop_bound(env, monkeypatch):
    # The hop bound alone: the time budget has its own test.
    monkeypatch.setattr(env.hooks, "LINEAGE_BUDGET", 60.0)
    device = Device("a")
    env.subscribe(device)
    bound = env.hooks.MAX_LINEAGE_HOPS
    _make_lineage_db(env.home, _compressed_chain(bound + 2))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session=f"api-{bound}")
    assert len(env.relay.requests) == 1
    env.relay.requests.clear()
    _turn(env, platform="api_server", session=f"api-{bound + 1}")
    assert env.relay.requests == []


@pytest.mark.parametrize("marker", ["_branched_from", "_delegate_from", "_reset_from"])
def test_lineage_lookup_does_not_follow_a_fork(env, marker):
    # A branch, delegate or reset child of a compressed session is its own chat.
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, [
        ("api-0", None, "compression", None),
        ("api-1", "api-0", None, json.dumps({marker: "api-0"})),
    ])
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-1")
    assert env.relay.requests == []


@pytest.mark.parametrize("marker", ["_branched_from", "_delegate_from", "_reset_from"])
def test_lineage_lookup_stops_where_hermes_tip_walk_stops(env, marker):
    # A worker's compression copies its parent's fork marker onto the
    # continuation (`persistence/sqlite/workers/_compression.py`), and
    # Hermes's tip walk (`_CHAIN_STEP_SQL`) does not step onto a child with
    # any marker: the chat stays listed and run as api-b, without api-c's reply.
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, [
        ("api-a", None, None, None),
        ("api-b", "api-a", "compression", json.dumps({marker: "api-a"})),
        ("api-c", "api-b", None, json.dumps({marker: "api-a"})),
    ])
    assert env.op({"op": "watch", "session_id": "api-b", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-c")
    assert env.relay.requests == []


def test_lineage_lookup_reaches_a_watched_branch_from_its_compression_child(env):
    # The agent's compression gives the continuation its own model_config
    # (`agent/conversation_compression.py`), with no fork marker: Hermes's tip
    # walk steps from the branch api-b onto api-c.
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, [
        ("api-a", None, None, None),
        ("api-b", "api-a", "compression", json.dumps({"_branched_from": "api-a"})),
        ("api-c", "api-b", None, json.dumps({"max_iterations": 90})),
    ])
    assert env.op({"op": "watch", "session_id": "api-b", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-c")
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-b"


def test_lineage_lookup_skips_a_sibling_the_chain_does_not_go_through(env):
    # Hermes's tip walk prefers the child that continued the chain over a
    # stale sibling (a late websocket's), so the chat lives on in api-1's line.
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, [
        ("api-0", None, "compression", None),
        ("api-1", "api-0", "compression", None),
        ("api-2", "api-1", None, None),
        ("api-stale", "api-0", None, None),
    ])
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-stale")
    assert env.relay.requests == []
    _turn(env, platform="api_server", session="api-2")
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-0"


@pytest.mark.parametrize("reply_in, pushed", [("api-live", True), ("api-reaped", False)])
def test_lineage_lookup_prefers_the_live_continuation_to_a_closed_one(env, reply_in, pushed):
    # A closed sibling (a late websocket's, reaped) ranks below the open
    # continuation in Hermes's tip walk, however recently it was active.
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, [
        ("api-0", None, "compression", None),
        ("api-live", "api-0", None, None, {"last_activity_at": 1_760_000_100.0}),
        ("api-reaped", "api-0", "ws_orphan_reap", None, {"last_activity_at": 1_760_000_900.0}),
    ])
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session=reply_in)
    assert len(env.relay.requests) == (1 if pushed else 0)


@pytest.mark.parametrize("times, pushed", [
    # The other live child was active more recently.
    ({"last_activity_at": 1_760_000_100.0}, False),
    # Its heartbeat lags; the reply's newest message is newer.
    ({"last_activity_at": 1_760_000_100.0, "messages": [1_760_000_950.0]}, True),
    # Nothing recorded: the later start wins, as `started_at` breaks the tie.
    ({"started_at": 1_760_000_500.0}, True),
])
def test_lineage_lookup_ranks_live_continuations_by_last_activity(env, times, pushed):
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, [
        ("api-0", None, "compression", None),
        ("api-reply", "api-0", None, None, times),
        ("api-other", "api-0", None, None, {"started_at": 1_760_000_200.0,
                                             "last_activity_at": 1_760_000_900.0}
         if "last_activity_at" in times else {"started_at": 1_760_000_200.0}),
    ])
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-reply")
    assert len(env.relay.requests) == (1 if pushed else 0)


def test_lineage_lookup_does_not_take_a_delegate_for_the_chat_that_delegated_it(env):
    # A worker's first segment whose marker a continue rewrote to name its
    # delegator's newer segment (`_first_segments_not_marked_with_their_parent`
    # in Hermes's `persistence/sqlite/_schema_ddl.py`) is the worker's own run.
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, [
        ("api-d", None, "compression", None),
        ("api-d2", "api-d", None, None),
        ("api-w", "api-d", None, json.dumps({"_delegate_from": "api-d2"})),
    ])
    assert env.op({"op": "watch", "session_id": "api-d", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-w")
    assert env.relay.requests == []


def test_lineage_lookup_never_waits_long_on_a_busy_state_db(env, later):
    # The lookup runs on the two send threads every profile shares: a reply
    # nobody watches must not hold one while Hermes writes `state.db`.
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, _compressed_chain(3))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    writer = sqlite3.connect(env.home / "state.db")
    writer.execute("BEGIN EXCLUSIVE")
    try:
        started = time.monotonic()
        _turn(env, platform="api_server", session="api-2")
        waited = time.monotonic() - started
    finally:
        writer.rollback()
        writer.close()
    assert env.relay.requests == []
    assert waited < env.hooks.LINEAGE_BUSY_TIMEOUT + env.hooks.LINEAGE_BUDGET
    later.run_due(env)  # the store is free again
    assert len(env.relay.requests) == 1


@pytest.mark.parametrize("model_config, pushed", [
    # A row a subagent created under the chat, with no marker left (an old or
    # damaged delegate row): Hermes's tip walk does not step onto it.
    (None, False),
    # The chat adopted it, so it is the chat's conversation.
    (json.dumps({"_chat_adopted": True}), True),
])
def test_lineage_lookup_does_not_take_a_subagent_row_for_the_chat(env, model_config, pushed):
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, [
        ("api-0", None, "compression", None, {"created_source": "api_server"}),
        ("api-sub", "api-0", None, model_config, {"created_source": "subagent"}),
    ])
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-sub")
    assert len(env.relay.requests) == (1 if pushed else 0)


def test_lineage_lookup_walks_a_store_from_before_created_source(env):
    # Hermes 0.21.x has no `created_source`; its tip walk has no subagent clause.
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(3), created_source=False)
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-2")
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-0"


def test_lineage_lookup_reaches_a_root_far_up_a_long_chat(env, monkeypatch):
    monkeypatch.setattr(env.hooks, "LINEAGE_BUDGET", 60.0)
    # An app that watches the chat's first session, in a chat Hermes compressed
    # some 180 times.
    device = Device("a")
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(200))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-199")
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-0"


def test_lineage_lookup_stops_on_a_cycle(env):
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, [
        ("api-a", "api-b", "compression", None),
        ("api-b", "api-a", "compression", None),
        ("api-c", "api-b", None, None),
    ])
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-c")
    assert env.relay.requests == []


# -- waiting prompts ------------------------------------------------------------

class _Later:
    """Stands in for the grace scheduler and its clock: runs what waits only when a test says so."""

    def __init__(self) -> None:
        self.pending: Dict[Any, Any] = {}
        self.now = 1000.0

    @property
    def calls(self) -> list:
        return list(self.pending.values())

    def call_later(self, key: str, delay: float, fn: Any, *args: Any) -> None:
        self.pending[key] = (delay, fn, args)

    def cancel(self, key: str) -> None:
        self.pending.pop(key, None)

    def fire(self) -> None:
        due, self.pending = self.pending, {}
        self.now += max((delay for delay, _, _ in due.values()), default=0.0)
        for _, fn, args in due.values():
            fn(*args)

    def run_due(self, env) -> None:
        self.fire()
        env.hooks.dispatcher.join()
        env.hooks.waiting_dispatcher.join()
        env.hooks.waiting_again_dispatcher.join()

    def run_out(self, env) -> None:
        for _ in range(20):
            self.run_due(env)
        assert self.pending == {}


@pytest.fixture
def later(env, monkeypatch):
    timer = _Later()
    monkeypatch.setattr(env.hooks, "scheduler", timer)
    monkeypatch.setattr(env.hooks, "time", types.SimpleNamespace(time=time.time, monotonic=lambda: timer.now))
    monkeypatch.setattr(env.hooks.random, "uniform", lambda low, high: low)
    return timer


def _ask(env, *, platform="mobile", session="sess-1", request="req-1",
         prompt="Run cleanup.sh in ~/notes/clients?"):
    env.hooks.on_human_input_request(
        kind="approval", request_id=request, session_id=session, session_key="", platform=platform,
        prompt=prompt)


def _answer(env, *, session="sess-1", request="req-1"):
    env.hooks.on_human_input_resolved(
        kind="approval", request_id=request, session_id=session, session_key="", platform="mobile",
        prompt="", outcome="approved")


def test_a_prompt_still_open_after_its_grace_pushes_waiting_to_devices_that_want_it(env, later):
    wants = Device("wants", events=["reply", "reply_failed", "waiting"])
    older = Device("older", events=["reply", "reply_failed", "cron"])
    env.subscribe(wants)
    env.subscribe(older)
    _make_state_db(env.home, "sess-1", "Refactor plan")
    _ask(env)
    assert [delay for delay, _, _ in later.calls] == [env.hooks.WAITING_GRACE_SECONDS] == [10.0]
    assert env.relay.requests == []
    later.run_due(env)
    [request] = env.pushes_for(wants)
    assert env.pushes_for(older) == []
    payload = wants.open(request)
    assert {k: payload[k] for k in ("k", "src", "ids", "t", "b", "dk", "g")} == {
        "k": "waiting", "src": "hermes", "ids": {"session": "sess-1"}, "t": "Refactor plan", "b": "",
        "dk": "hermes:sess-1:waiting:req-1", "g": "hermes:sess-1",
    }
    assert "cleanup" not in json.dumps(payload)


def test_a_prompt_answered_inside_its_grace_pushes_nothing(env, later):
    env.subscribe(Device("wants", events=["waiting"]))
    _ask(env)
    _answer(env)
    later.run_due(env)
    assert env.relay.requests == []


def test_a_prompt_answered_while_its_push_waits_for_a_send_thread_pushes_nothing(env, later, monkeypatch):
    # Both send threads were busy: the timer had queued the push, and the
    # answer then came before a thread took it.
    class _Busy:
        def __init__(self) -> None:
            self.queued: list = []

        def submit(self, fn: Any, *args: Any) -> bool:
            self.queued.append((fn, args))
            return True

        def join(self) -> None:
            pass

    busy = _Busy()
    monkeypatch.setattr(env.hooks, "waiting_dispatcher", busy)
    env.subscribe(Device("wants", events=["waiting"]))
    _ask(env)
    later.run_due(env)
    assert len(busy.queued) == 1
    _answer(env)
    for fn, args in busy.queued:
        fn(*args)
    assert env.relay.requests == []


@pytest.mark.parametrize("status", [0, 408, 429, 500, 503])
def test_a_waiting_push_that_failed_in_passing_is_sent_again(env, later, status):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.fail = status == 0
    env.relay.status = status
    _ask(env)
    later.run_due(env)
    assert [delay for delay, _, _ in later.calls] == [10.0]
    env.relay.fail, env.relay.status = False, 201
    env.relay.requests.clear()
    later.run_due(env)
    [request] = env.pushes_for(device)
    # The same key, so a device that did get the first one stays quiet.
    assert device.open(request)["dk"] == "hermes:sess-1:waiting:req-1"
    assert (later.pending, env.hooks._prompts) == ({}, {})


def test_only_the_device_that_did_not_accept_is_sent_a_waiting_push_again(env, later):
    good, bad = Device("good", events=["waiting"]), Device("bad", events=["waiting"])
    env.subscribe(good)
    env.subscribe(bad)
    env.relay.by_endpoint[bad.endpoint] = 502
    _ask(env)
    later.run_due(env)
    later.run_due(env)
    assert (len(env.pushes_for(good)), len(env.pushes_for(bad))) == (1, 2)
    # Push turned off there: nothing more goes to it.
    assert env.op({"op": "unsubscribe", "sid": bad.sid})["removed"]
    later.run_due(env)
    assert len(env.pushes_for(bad)) == 2
    assert (later.pending, env.hooks._prompts) == ({}, {})


def test_a_device_that_turned_waiting_off_between_tries_is_not_sent_it_again(env, later):
    # The app registers again under the same sid, with the kinds it wants now.
    off, on = Device("off", events=["reply", "waiting"]), Device("on", events=["waiting"])
    env.subscribe(off)
    env.subscribe(on)
    env.relay.status = 503
    _ask(env)
    later.run_due(env)
    off.events = ["reply"]
    env.subscribe(off)
    later.run_due(env)
    assert (len(env.pushes_for(off)), len(env.pushes_for(on))) == (1, 2)
    # A test push still goes to the device it names, whatever kinds it wants.
    env.relay.status = 201
    assert env.op({"op": "test", "sid": off.sid, "nonce": "n"}) == {"ok": True, "push_status": 201}


def test_a_try_that_waited_past_the_prompts_news_is_not_sent(env, later, caplog):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.status = 503
    _ask(env)
    later.run_due(env)
    # The next try comes due in time, and then waits behind slow sends.
    [(delay, fn, args)] = later.calls
    later.pending.clear()
    later.now += 900.0
    fn(*args)
    env.hooks.waiting_again_dispatcher.join()
    assert len(env.pushes_for(device)) == 1
    assert (later.pending, env.hooks._prompts) == ({}, {})
    assert "kind=waiting gave_up=late" in caplog.text


def test_a_waiting_push_is_dated_when_its_prompt_opened(env, later, monkeypatch):
    # A device shows one more than 15 minutes old quietly: a late try must not look new.
    clock = types.SimpleNamespace(now=1_800_000_000.0)
    monkeypatch.setattr(env.hooks.time, "time", lambda: clock.now)
    monkeypatch.setattr(env.sender.time, "time", lambda: clock.now)
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.status = 503
    _ask(env)
    for _ in range(3):
        clock.now += 60.0
        later.run_due(env)
    assert [device.open(r)["ts"] for r in env.pushes_for(device)] == [1_800_000_000] * 3


@pytest.mark.parametrize("again", [False, True])
def test_an_answer_stops_a_push_that_is_still_going_round_the_devices(env, later, again):
    devices = [Device(name, events=["waiting"]) for name in ("one", "two")]
    for device in devices:
        env.subscribe(device)
    env.relay.status = 503
    _ask(env)
    if again:
        later.run_due(env)
        env.relay.requests.clear()
    for device in devices:
        env.relay.meanwhile[device.endpoint] = lambda: _answer(env)
    later.run_due(env)
    assert len(env.relay.requests) == 1
    assert later.pending == {}


def test_a_watch_that_ends_while_a_push_is_sent_again_stops_it_before_the_next_device(env, later):
    devices = [Device(name, events=["waiting"]) for name in ("one", "two")]
    for device in devices:
        env.subscribe(device)
    env.relay.status = 503
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 3600})["ok"]
    _ask(env, platform="api_server", session="api-1")
    later.run_due(env)
    env.relay.requests.clear()
    # A voice call begins while the first of them is being sent to.
    for device in devices:
        env.relay.meanwhile[device.endpoint] = lambda: env.op({"op": "unwatch", "session_id": "api-1"})
    later.run_due(env)
    assert len(env.relay.requests) == 1
    later.run_out(env)
    assert len(env.relay.requests) == 1
    assert env.hooks._prompts == {}


def test_tries_end_with_the_watch_but_not_because_it_cannot_be_read(env, later, unreadable):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.status = 503
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 3600})["ok"]
    _ask(env, platform="api_server", session="api-1")
    later.run_due(env)
    unreadable.add("watches.json")
    later.run_due(env)
    assert len(env.pushes_for(device)) == 2
    unreadable.clear()
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ended"] == 1
    later.run_due(env)
    assert len(env.pushes_for(device)) == 2
    assert (later.pending, env.hooks._prompts) == ({}, {})


@pytest.mark.parametrize("status", [400, 404, 410, 413])
def test_a_waiting_push_refused_for_good_is_not_sent_again(env, later, status):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.status = status
    _ask(env)
    later.run_due(env)
    assert len(env.pushes_for(device)) == 1
    assert (later.pending, env.hooks._prompts) == ({}, {})


def test_a_prompt_answered_between_tries_is_not_sent_again(env, later):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.status = 503
    _ask(env)
    later.run_due(env)
    _answer(env)
    assert later.pending == {}
    # And one answered while its push was on the way.
    env.relay.meanwhile[device.endpoint] = lambda: _answer(env, request="req-2")
    _ask(env, request="req-2")
    later.run_due(env)
    assert len(env.pushes_for(device)) == 2
    assert later.pending == {}


def test_a_waiting_push_is_tried_with_growing_waits_for_fifteen_minutes(env, later, caplog):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    env.relay.status = 503
    _ask(env)
    opened, tried = later.now, []
    with caplog.at_level("INFO", logger=env.hooks.logger.name):
        while later.pending:
            later.run_due(env)
            tried.append(later.now - opened)
    assert tried[:6] == [10.0, 20.0, 40.0, 70.0, 130.0, 190.0]
    assert 840.0 < tried[-1] <= 900.0
    assert len(env.pushes_for(device)) == len(tried)
    assert env.hooks._prompts == {}
    assert "kind=waiting gave_up=1" in caplog.text


def test_a_retry_after_is_kept_to(env, later):
    slow, soon = Device("slow", events=["waiting"]), Device("soon", events=["waiting"])
    env.subscribe(slow)
    env.subscribe(soon)
    env.relay.status = 429
    env.relay.retry_after[slow.endpoint] = "45"
    _ask(env)
    later.run_due(env)
    later.run_due(env)
    assert (len(env.pushes_for(slow)), len(env.pushes_for(soon))) == (1, 2)
    env.relay.retry_after[slow.endpoint] = "3600"
    while later.pending:
        later.run_due(env)
    # Longer than the prompt is news: not tried again.
    assert len(env.pushes_for(slow)) == 2


@pytest.mark.parametrize("value,seconds", [
    ("30", 30.0), ("", 0.0), ("soon", 0.0), ("-5", 0.0), ("9" * 400, float("inf")),
    ("Thu, 01 Jan 1970 00:00:00 GMT", 0.0),
])
def test_retry_after_reads_a_number_or_a_date(env, value, seconds):
    assert env.sender.retry_after(httpx.Response(429, headers={"Retry-After": value})) == seconds


def test_waits_between_tries_are_spread_a_little_and_never_shorter(env):
    waits = [env.hooks._pause(1, 0.0) for _ in range(200)]
    assert all(20.0 <= wait <= 24.0 for wait in waits) and len(set(waits)) > 1
    assert all(env.hooks._pause(1, 45.0) >= 45.0 for _ in range(50))


def test_a_full_waiting_lane_keeps_the_prompt_until_there_is_room(env, later, monkeypatch):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    working = env.hooks.waiting_dispatcher
    monkeypatch.setattr(env.hooks, "waiting_dispatcher", env.hooks.Dispatcher(workers=0, maxsize=1))
    _ask(env, request="req-0")
    _ask(env, request="req-1")
    later.fire()
    assert [(key, delay) for key, (delay, _, _) in later.pending.items()] == [("req-1", 1.0)]
    # Longer than a prompt with no watch is looked at again.
    for _ in range(30):
        later.fire()
    monkeypatch.setattr(env.hooks, "waiting_dispatcher", working)
    later.run_due(env)
    [request] = env.pushes_for(device)
    assert device.open(request)["dk"].endswith(":req-1")


def test_tries_again_never_hold_up_another_prompts_first_try(env, later, monkeypatch):
    # The lane for tries again is stuck on a device that does not answer.
    monkeypatch.setattr(env.hooks, "waiting_again_dispatcher", env.hooks.Dispatcher(workers=0, maxsize=1))
    good, bad = Device("good", events=["waiting"]), Device("bad", events=["waiting"])
    env.subscribe(good)
    env.subscribe(bad)
    env.relay.by_endpoint[bad.endpoint] = 503
    for request in ("req-0", "req-1"):
        _ask(env, request=request)
    later.fire()
    env.hooks.waiting_dispatcher.join()
    later.fire()  # one takes the stuck lane's only place, the other waits for it
    assert list(later.pending) == ["req-1"]
    _ask(env, request="req-2")
    later.fire()
    env.hooks.waiting_dispatcher.join()
    assert len(env.pushes_for(good)) == 3


def test_a_prompt_being_sent_again_keeps_its_place_from_ones_nobody_watched(env, later, monkeypatch):
    monkeypatch.setattr(env.hooks, "_FIRST_TURNS_MAX", 2)
    env.subscribe(Device("wants", events=["waiting"]))
    env.relay.status = 503
    _ask(env, platform="local", session="desk-1", request="w-1")
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    later.run_due(env)
    for index in range(3):
        _ask(env, platform="local", session=f"other-{index}", request=f"o-{index}")
    assert list(env.hooks._prompts) == ["w-1", "o-1", "o-2"]


def test_prompts_nobody_asked_for_schedule_nothing(env, later):
    env.subscribe(Device("replies-only", events=["reply", "reply_failed"]))
    for index in range(20):
        _ask(env, request=f"req-{index}")
    _ask(env, platform="api_server", session="api-1", request="req-api")
    assert later.pending == {}


def test_an_answered_prompt_leaves_no_timer(env, later):
    env.subscribe(Device("wants", events=["waiting"]))
    _ask(env)
    assert list(later.pending) == ["req-1"]
    _answer(env)
    assert later.pending == {}


def test_pending_prompts_and_their_timers_stay_bounded_under_a_burst(env, later, monkeypatch):
    monkeypatch.setattr(env.hooks, "_PROMPTS_MAX", 4)
    env.subscribe(Device("wants", events=["waiting"]))
    for index in range(10):
        _ask(env, request=f"req-{index}")
    assert list(later.pending) == ["req-6", "req-7", "req-8", "req-9"]
    assert list(env.hooks._prompts) == ["req-6", "req-7", "req-8", "req-9"]


def test_waiting_pushes_never_take_a_replys_place(env, later, monkeypatch):
    # Waiting pushes queue on their own small lane: with that full, a reply
    # still goes out.
    lane = env.hooks.Dispatcher(workers=0, maxsize=2)
    monkeypatch.setattr(env.hooks, "waiting_dispatcher", lane)
    device = Device("wants", events=["reply", "waiting"])
    env.subscribe(device)
    for index in range(3):
        _ask(env, request=f"req-{index}")
    later.fire()
    assert lane._queue.qsize() == 2
    _turn(env)
    assert [device.open(r)["k"] for r in env.pushes_for(device)] == ["reply"]


def test_one_scheduler_thread_holds_every_pending_prompt(env):
    timer = env.hooks._Scheduler()
    before = threading.active_count()
    for index in range(50):
        timer.call_later(f"req-{index}", 3600.0, lambda: None)
    assert threading.active_count() - before == 1
    timer.cancel("req-0")
    assert timer.pending() == 49


def test_a_waiting_prompt_follows_the_watch_rule(env, later, caplog):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    caplog.set_level(logging.INFO)
    _ask(env, platform="api_server", session="api-1")
    _ask(env, platform="telegram", session="tg-1", request="req-2")
    later.run_out(env)
    assert env.relay.requests == []
    assert "conduit push: kind=waiting skipped=unwatched" in caplog.text
    # A watched chat Hermes compressed into the prompt's session pushes as itself.
    _make_lineage_db(env.home, _compressed_chain(2))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _ask(env, platform="api_server", session="api-1", request="req-3")
    later.run_due(env)
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-0"


@pytest.mark.parametrize("platform", ["local", "api_server"])
def test_a_prompt_before_the_first_watch_pushes_once_the_watch_lands(env, later, platform):
    # The app waits at most 2 s for a chat's first watch, and a Responses turn
    # sends it alongside the run: one landing within the grace still counts.
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    _ask(env, platform=platform, session="desk-1")
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    later.run_due(env)
    [request] = env.pushes_for(device)
    assert device.open(request)["ids"]["session"] == "desk-1"


def test_a_prompt_in_a_continuation_pushes_once_the_first_watch_lands_on_its_chat(env, later):
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(3))
    _ask(env, platform="local", session="api-2")
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    later.run_due(env)
    [request] = env.pushes_for(device)
    assert device.open(request)["ids"]["session"] == "api-0"


@pytest.mark.parametrize("beside", [False, True], ids=["alone", "beside-another"])
@pytest.mark.parametrize("gap", ["expired", "unreadable"])
def test_a_watched_prompt_due_in_a_gap_pushes_once_its_watch_is_back(env, later, unreadable, gap, beside):
    # Its watch ran out during the grace and a turn renews it, or the file can't be read. Another chat's
    # watch says nothing about it.
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    if beside:
        assert env.op({"op": "watch", "session_id": "another-session", "ttl": 600})["ok"]
    _ask(env, platform="local", session="desk-1")
    if gap == "expired":
        env.store.Store(env.home).unwatch(["desk-1"])
    else:
        unreadable.add("watches.json")
    later.run_due(env)
    assert env.relay.requests == []
    unreadable.clear()
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    later.run_out(env)
    assert len(env.pushes_for(device)) == 1


def test_a_watched_prompt_answered_or_never_renewed_pushes_nothing(env, later):
    env.subscribe(Device("wants", events=["waiting"]))
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    _ask(env, platform="local", session="desk-1", request="answered")
    _ask(env, platform="local", session="desk-1", request="open")
    env.store.Store(env.home).unwatch(["desk-1"])
    later.run_due(env)
    _answer(env, session="desk-1", request="answered")
    assert list(later.pending) == ["open"]
    later.run_out(env)
    assert env.hooks._prompts == {}
    assert env.relay.requests == []


# What Hermes stores, as (source, created_source): a chat Conduit made as `gui` is the second.
@pytest.mark.parametrize("source, created_source, accepted", [
    ("api_server", "api_server", True), ("local", "desktop", True), ("local", "mobile", True),
    ("mobile", "mobile", True), ("gui", None, True), ("desktop", "desktop", True), ("local", None, True),
    ("telegram", "telegram", False), ("cli", "cli", False), ("local", "cli", False), ("local", "tui", False),
    ("cron", "cron", False), ("bot_room", None, False),
])
def test_only_sessions_of_the_kinds_conduit_uses_can_be_watched(env, later, source, created_source, accepted):
    device = Device("a", events=["reply", "waiting"])
    env.subscribe(device)
    # Watched before Hermes stored the session, which nothing can refuse yet.
    assert env.op({"op": "watch", "session_id": "chat-1", "ttl": 600})["ok"]
    _make_lineage_db(env.home, [("chat-1", None, None, None, {"created_source": created_source})])
    with sqlite3.connect(env.home / "state.db") as conn:
        conn.execute("UPDATE sessions SET source = ?", (source,))
    conn.close()
    _end_turn(env, "chat-1", platform="local")
    _ask(env, platform="local", session="chat-1")
    later.run_out(env)
    assert [device.open(r)["k"] for r in env.pushes_for(device)] == (["reply", "waiting"] if accepted else [])
    answer = env.op({"op": "watch", "session_id": "chat-1", "ttl": 600})
    assert answer["ok"] if accepted else answer == {"ok": False, "error": "invalid_session_id"}
    assert env.op({"op": "unwatch", "session_id": "chat-1"}) == {"ok": True, "ended": 1}


def test_a_store_from_before_created_source_still_tells_a_messaging_chat(env):
    _make_lineage_db(env.home, _compressed_chain(2), created_source=False)
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    with sqlite3.connect(env.home / "state.db") as conn:
        conn.execute("UPDATE sessions SET source = 'telegram' WHERE id = 'api-1'")
    conn.close()
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600}) == {"ok": False, "error": "invalid_session_id"}


def test_prompts_on_a_profile_nobody_watches_hold_few_places(env, later, monkeypatch):
    monkeypatch.setattr(env.hooks, "_FIRST_TURNS_MAX", 2)
    env.subscribe(Device("replies", events=["reply"]))
    _ask(env, platform="local", session="other-0", request="o-0")
    assert later.pending == {}  # no device asked for `waiting`
    env.subscribe(Device("wants", events=["waiting"]))
    _ask(env, platform="mobile", session="m-1", request="m-1")
    for index in range(4):
        _ask(env, platform="local", session=f"other-{index}", request=f"o-{index}")
    assert list(env.hooks._prompts) == ["m-1", "o-2", "o-3"]
    assert list(later.pending) == ["m-1", "o-2", "o-3"]


@pytest.mark.parametrize("state", ["another-watched", "unreadable"])
def test_prompts_in_chats_not_known_to_be_watched_hold_few_places(env, later, unreadable, monkeypatch, state):
    monkeypatch.setattr(env.hooks, "_FIRST_TURNS_MAX", 2)
    env.subscribe(Device("wants", events=["waiting"]))
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    if state == "unreadable":
        unreadable.add("watches.json")
    for index in range(4):
        _ask(env, platform="cli", session=f"other-{index}", request=f"o-{index}")
    assert list(env.hooks._prompts) == ["o-2", "o-3"]


def test_prompts_nobody_watched_never_take_a_place_on_the_waiting_lane(env, later, monkeypatch):
    # The lane's one worker is busy: a full queue would hold up a prompt that
    # comes due next.
    lane = env.hooks.Dispatcher(workers=0, maxsize=8)
    monkeypatch.setattr(env.hooks, "waiting_dispatcher", lane)
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    for index in range(8):
        _ask(env, platform="local", session=f"other-{index}", request=f"o-{index}")
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    later.fire()
    assert lane._queue.qsize() == 0
    _ask(env, platform="local", session="desk-1", request="w-1")
    later.fire()
    fn, args = lane._queue.get_nowait()
    fn(*args)
    [request] = env.pushes_for(device)
    assert device.open(request)["ids"]["session"] == "desk-1"


def test_a_full_prompt_list_gives_up_only_prompts_nobody_watched(env, later, monkeypatch):
    monkeypatch.setattr(env.hooks, "_PROMPTS_MAX", 3)
    env.subscribe(Device("wants", events=["waiting"]))
    _ask(env, platform="mobile", session="m-0", request="m-0")
    _ask(env, platform="local", session="other-0", request="o-0")
    _ask(env, platform="mobile", session="m-1", request="m-1")
    # A watched or `mobile` prompt takes the place of one nobody watched first.
    _ask(env, platform="mobile", session="m-2", request="m-2")
    assert list(env.hooks._prompts) == ["m-0", "m-1", "m-2"]
    # With none of those left, a prompt nobody watched gets no place.
    _ask(env, platform="local", session="other-1", request="o-1")
    assert list(env.hooks._prompts) == ["m-0", "m-1", "m-2"]
    assert list(later.pending) == ["m-0", "m-1", "m-2"]


def test_waiting_is_never_sent_to_a_subscription_that_did_not_ask_for_it(env, later):
    # An app that names no events, and every subscription from before `waiting`,
    # keep the kinds they had.
    assert env.op({"op": "subscribe", "sub": {
        k: v for k, v in Device("default").sub().items() if k != "events"}}) == {"ok": True}
    older = Device("older", events=["reply", "reply_failed", "cron"])
    env.subscribe(older)
    before = json.loads((env.home / "conduit_push" / "subscriptions.json").read_text())
    _ask(env)
    later.run_due(env)
    assert env.relay.requests == []
    assert json.loads((env.home / "conduit_push" / "subscriptions.json").read_text()) == before
    stored = {sub["sid"]: sub["events"] for sub in env.store.Store(env.home).subscriptions()}
    assert sorted(stored.values()) == [["reply", "reply_failed", "cron"]] * 2


# -- sessions Conduit watches, whatever their platform -----------------------------

@pytest.mark.parametrize("platform", ["local", "cli", "gui"])
def test_a_session_conduit_watches_notifies_whatever_its_platform(env, later, platform):
    # A desktop-mode chat on a session authority runs as `local`: Conduit's
    # watch is what says it is Conduit's.
    device = Device("a", events=["reply", "reply_failed", "waiting"])
    env.subscribe(device)
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    _turn(env, platform=platform, session="desk-1", turn="desk-1:t1")
    _turn(env, platform=platform, session="desk-1", turn="desk-1:t2", failed=True)
    _ask(env, platform=platform, session="desk-1")
    later.run_due(env)
    kinds = [device.open(r)["k"] for r in env.pushes_for(device)]
    assert kinds == ["reply", "reply_failed", "waiting"]


@pytest.mark.parametrize("platform", ["local", "cli", "gui"])
def test_a_session_conduit_does_not_watch_never_notifies(env, later, platform):
    # Hermes Desktop's or the web app's own chat, with or without other
    # sessions watched.
    env.subscribe(Device("a", events=["reply", "reply_failed", "waiting"]))
    _turn(env, platform=platform, session="desk-other")
    _ask(env, platform=platform, session="desk-other")
    later.run_due(env)
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    _turn(env, platform=platform, session="desk-other", turn="desk-other:t2")
    _ask(env, platform=platform, session="desk-other", request="req-2")
    later.run_due(env)
    assert env.relay.requests == []


def test_a_first_watch_landing_while_the_turn_ends_still_pushes_its_reply(env):
    # Conduit's first watch on a profile can reach the plugin after the reply
    # is written and before the turn ends: the app then counts on this push.
    device = Device("a")
    env.subscribe(device)
    env.hooks.on_post_llm_call(session_id="desk-1", turn_id="desk-1:t1", assistant_response="Done.",
                               platform="local")
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    env.hooks.on_session_end(session_id="desk-1", turn_id="desk-1:t1", failed=False, interrupted=False,
                             platform="local")
    env.hooks.dispatcher.join()
    [request] = env.pushes_for(device)
    assert device.open(request)["ids"]["session"] == "desk-1"


def _end_turn(env, session: str, *, turn: str = "t1", platform: str = "api_server", **ending: Any) -> None:
    _turn(env, platform=platform, session=session, turn=f"{session}:{turn}", **ending)


def test_a_watch_after_the_turn_ended_pushes_nothing_of_it(env, later):
    # A spoken reply's chat is watched again for the typed turn after it.
    env.subscribe(Device("a"))
    assert env.op({"op": "watch", "session_id": "another-session", "ttl": 600})["ok"]
    _end_turn(env, "desk-1")
    assert env.op({"op": "watch", "session_id": "desk-1", "ttl": 600})["ok"]
    later.run_out(env)
    assert env.relay.requests == []


@pytest.fixture
def unreadable(env, monkeypatch):
    """Names of state files that can't be read now."""
    names: set = set()
    read_text = Path.read_text

    def read(path, *args: Any, **kwargs: Any) -> str:
        if path.name in names:
            raise OSError("too many open files")
        return read_text(path, *args, **kwargs)

    monkeypatch.setattr(Path, "read_text", read)
    return names


@pytest.fixture
def busy_db(env):
    """Makes ``state.db`` unreadable while it is held."""
    writers: list = []

    def hold(held: bool) -> None:
        if held:
            writers.append(sqlite3.connect(env.home / "state.db"))
            writers[-1].execute("BEGIN EXCLUSIVE")
        else:
            writer = writers.pop()
            writer.rollback()
            writer.close()

    yield hold
    while writers:
        hold(False)


@pytest.mark.parametrize("source, pushed", [("api_server", True), ("telegram", False)])
def test_a_failed_lookup_approves_nothing_and_is_tried_again(env, later, busy_db, source, pushed):
    device = Device("a", events=["reply", "waiting"])
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(2))
    # Watched before Hermes was known to say what it is.
    env.store.Store(env.home).watch("api-0", 600)
    with sqlite3.connect(env.home / "state.db") as conn:
        conn.execute("UPDATE sessions SET source = ?", (source,))
    conn.close()
    for act in (lambda: _end_turn(env, "api-0"), lambda: _ask(env, platform="local", session="api-0")):
        sent = len(env.relay.requests)
        busy_db(True)
        act()
        env.hooks.dispatcher.join()
        later.run_due(env)
        assert len(env.relay.requests) == sent
        busy_db(False)
        later.run_out(env)
    assert [device.open(r)["k"] for r in env.pushes_for(device)] == (["reply", "waiting"] if pushed else [])


def test_a_lookup_that_keeps_failing_ends_with_its_deadline(env, later, busy_db):
    env.subscribe(Device("a", events=["reply", "waiting"]))
    _make_lineage_db(env.home, _compressed_chain(2))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    busy_db(True)
    started = later.now
    _end_turn(env, "api-0")
    env.hooks.dispatcher.join()
    while later.pending:
        later.run_due(env)
    assert later.now - started <= env.hooks.RECHECK_WINDOW
    _ask(env, platform="local", session="api-0")
    later.run_out(env)
    assert env.hooks._prompts == {}
    busy_db(False)
    later.run_out(env)
    assert env.relay.requests == []


def test_turns_on_a_profile_nobody_watches_hold_few_replies(env, monkeypatch):
    monkeypatch.setattr(env.hooks, "_FIRST_TURNS_MAX", 2)
    for index in range(3):  # no device yet: nothing is kept at all
        env.hooks.on_post_llm_call(session_id=f"other-{index}", turn_id="t", assistant_response="x",
                                   platform="local")
    assert env.hooks._first_turns == {}
    env.subscribe(Device("a"))
    for index in range(5):
        env.hooks.on_post_llm_call(session_id=f"other-{index}", turn_id="t", assistant_response="x",
                                   platform="local")
    assert list(env.hooks._first_turns) == [("other-3", "t"), ("other-4", "t")]
    assert env.hooks._pending == {}


def test_a_watched_desktop_mode_chat_hermes_compressed_pushes_as_itself(env, later):
    device = Device("a", events=["reply", "waiting"])
    env.subscribe(device)
    _make_lineage_db(env.home, _compressed_chain(3))
    assert env.op({"op": "watch", "session_id": "api-0", "ttl": 600})["ok"]
    _turn(env, platform="local", session="api-2", turn="api-2:t1")
    _ask(env, platform="local", session="api-2")
    later.run_due(env)
    assert [device.open(r)["ids"]["session"] for r in env.pushes_for(device)] == ["api-0", "api-0"]


def test_reply_no_device_wants_is_logged(env, caplog):
    env.subscribe(Device("cron-only", events=["cron"]))
    caplog.set_level(logging.INFO)
    _turn(env)
    assert env.relay.requests == []
    assert "conduit push: kind=reply sent=0 (no subscribed device wants it)" in caplog.text


@pytest.mark.parametrize("platform", ["cron", "telegram", "cli", "tui", "desktop", "", None])
def test_other_platforms_never_push_replies_conduit_does_not_watch(env, platform):
    env.subscribe(Device("a"))
    env.op({"op": "watch", "session_id": "another-session", "ttl": 600})
    _turn(env, platform=platform)
    _turn(env, platform=platform, failed=True)
    assert env.relay.requests == []


def test_reply_respects_subscription_events(env):
    cron_only = Device("cron-only", events=["cron"])
    replies = Device("replies", events=["reply"])
    env.subscribe(cron_only)
    env.subscribe(replies)
    _turn(env)
    _turn(env, failed=True, turn="t2")
    assert env.pushes_for(cron_only) == []
    assert [replies.open(r)["k"] for r in env.pushes_for(replies)] == ["reply"]


def test_hooks_capture_the_profile_home_on_the_agent_thread(env, tmp_path):
    profile_home = tmp_path / "profile"
    profile_home.mkdir()
    device = Device("a")
    env.ops.handle({"op": "subscribe", "sub": device.sub()}, profile_home)
    env.hermes.home = profile_home
    env.hooks.on_post_llm_call(session_id="s", turn_id="t", assistant_response="hi", platform="mobile")
    env.hermes.home = env.home  # the worker thread must not re-resolve it
    env.hooks.on_session_end(session_id="s", turn_id="t", failed=False, interrupted=False, platform="mobile")
    env.hooks.dispatcher.join()
    assert len(env.pushes_for(device)) == 1


def test_hooks_never_raise(env, monkeypatch):
    def broken_home():
        raise RuntimeError("no home")

    monkeypatch.setattr(sys.modules["hermes_constants"], "get_hermes_home", broken_home)
    assert env.hooks.on_post_llm_call(session_id="s", turn_id="t", assistant_response="x", platform="mobile") is None
    assert env.hooks.on_session_end(session_id="s", turn_id="u", failed=True, interrupted=False,
                                    platform="mobile") is None
    assert env.hooks.on_post_llm_call(object(), platform=["weird"]) is None
    assert env.hooks.on_session_end(failed=True) is None


def test_full_queue_drops_instead_of_blocking(env):
    gate = threading.Event()
    dispatcher = env.hooks.Dispatcher(workers=1, maxsize=1)
    assert dispatcher.submit(gate.wait)
    time.sleep(0.05)  # the worker picks up the first job and blocks
    assert dispatcher.submit(lambda: None)
    assert not dispatcher.submit(lambda: None)
    gate.set()
    dispatcher.join()


def test_logs_carry_no_content(env, caplog):
    device = Device("a")
    env.subscribe(device)
    _make_state_db(env.home, "secret-session", "Secret title")
    caplog.set_level(logging.DEBUG)
    env.relay.fail = True
    _turn(env, session="secret-session", turn="secret-turn", text="secret reply text")
    env.relay.fail = False
    env.relay.status = 410
    _turn(env, session="secret-session", turn="secret-turn-2", text="secret reply text")
    text = caplog.text
    assert "conduit push" in text
    for secret in ("secret", "relay.example", device.sid, device.sub()["auth"]):
        assert secret not in text
    logging.getLogger("httpx").info("someone else's request")  # other httpx users still log
    assert "someone else's request" in caplog.text


# -- cron ------------------------------------------------------------------------

WRAPPED = (
    "Cronjob Response: Morning brief\n"
    "(job_id: job42)\n"
    "-------------\n\n"
    "## Weather\nSunny, **22°C**.\n\n"
    "To stop or manage this job, send me a new message (e.g. \"stop reminder Morning brief\")."
)


def test_cron_standalone_lane(env):
    device = Device("a")
    env.subscribe(device)
    result = run(env.adapter.standalone_send(PlatformConfig(), "devices", WRAPPED))
    assert result["success"] is True
    assert result["platform"] == "conduit"
    assert result["chat_id"] == "devices"
    [request] = env.relay.requests
    payload = device.open(request)
    assert payload["k"] == "cron"
    assert payload["t"] == "Morning brief"
    assert payload["b"] == "Weather Sunny, 22°C."
    assert payload["ids"]["job"] == "job42"
    run_id = payload["ids"]["run"]
    assert run_id.isdigit()
    assert payload["dk"] == f"cron:job42:{run_id}" == result["message_id"]
    assert payload["g"] == "cron:job42"
    assert request.headers["TTL"] == "259200"
    assert request.headers["Urgency"] == "normal"
    assert request.headers["Topic"] == wp.topic(device.auth, payload["dk"])


def test_cron_standalone_lane_reports_failures(env):
    assert run(env.adapter.standalone_send(PlatformConfig(), "devices", WRAPPED)) == {
        "error": "conduit: no subscribed devices"}
    env.subscribe(Device("a"))
    env.relay.status = 503
    assert run(env.adapter.standalone_send(PlatformConfig(), "devices", WRAPPED)) == {
        "error": "conduit: push rejected (503)"}
    env.relay.fail = True
    assert run(env.adapter.standalone_send(PlatformConfig(), "devices", WRAPPED)) == {
        "error": "conduit: push rejected (no answer)"}


def test_cron_live_lane_uses_job_metadata(env):
    device = Device("a")
    env.subscribe(device)
    env.hermes.jobs["j9"] = {"id": "j9", "name": "Nightly backup"}
    adapter = env.adapter.ConduitAdapter(PlatformConfig(enabled=True))
    assert run(adapter.connect()) is True
    result = run(adapter.send("devices", "Backup finished: 3 files.", metadata={"job_id": "j9", "notify": True}))
    assert result.success is True
    payload = device.open(env.relay.requests[0])
    assert (payload["k"], payload["t"], payload["b"]) == ("cron", "Nightly backup", "Backup finished: 3 files.")
    assert payload["ids"]["job"] == "j9"
    assert result.message_id == payload["dk"]


def test_cron_live_lane_failure_and_pruning(env):
    device = Device("a")
    env.subscribe(device)
    adapter = env.adapter.ConduitAdapter(PlatformConfig(enabled=True))
    env.relay.status = 410
    result = run(adapter.send("devices", WRAPPED, metadata={"job_id": "job42"}))
    assert result.success is False
    assert result.error == "conduit: push rejected (410)"
    assert env.op({"op": "list"})["sids"] == []


def test_cron_respects_subscription_events(env):
    replies_only = Device("r", events=["reply", "reply_failed"])
    env.subscribe(replies_only)
    assert "error" in run(env.adapter.standalone_send(PlatformConfig(), "devices", WRAPPED))
    assert env.relay.requests == []


CRON_HEADER = "Cronjob Response: Brief\n(job_id: j1)\n-------------\n\n"
CRON_FOOTER = '\n\nTo stop or manage this job, send me a new message (e.g. "stop reminder Brief").'


@pytest.mark.parametrize("output,body", [
    ("Sunny.", "Sunny."),
    ("Sunny." + CRON_FOOTER, "Sunny."),
    ("Sunny.  \n" + CRON_FOOTER + "\n\n  ", "Sunny."),
    ("Sunny." + CRON_FOOTER + "\nMore output.", "Sunny." + CRON_FOOTER + "\nMore output."),
    ("A" + CRON_FOOTER + "\nB" + CRON_FOOTER, "A" + CRON_FOOTER + "\nB"),
])
def test_cron_wrapper_parsing(env, output, body):
    assert env.adapter.parse_cron_content(CRON_HEADER + output) == ("j1", "Brief", body)
    assert env.adapter.parse_cron_content(CRON_HEADER + output, "meta") == ("meta", "Brief", body)


@pytest.mark.parametrize("filler", [" ", "\n", " \n", "-", "\n\nTo stop"], ids=repr)
def test_cron_wrapper_parsing_is_linear(env, filler):
    content = CRON_HEADER + "x" + filler * (1_000_000 // len(filler)) + "y" + CRON_FOOTER
    start = time.perf_counter()
    job, name, body = env.adapter.parse_cron_content(content)
    payload = env.sender.cron_payload(job, "1", name, body)
    assert time.perf_counter() - start < 0.25  # a 40 KB whitespace run used to take 4 s
    assert (job, name) == ("j1", "Brief") and body.endswith("y") and len(payload["b"]) <= 200


def test_cron_wrapper_header_is_read_from_a_bounded_prefix(env):
    long_name = "Cronjob Response: " + "n" * 10_000 + "\n(job_id: j1)\n---\n\nBody"
    assert env.adapter.parse_cron_content(long_name) == ("", "", long_name)


def test_cron_unwrapped_output_without_a_job(env):
    device = Device("a")
    env.subscribe(device)
    # Hermes's standalone lane passes no job id, so with cron.wrap_response: false
    # (or from the agent's send_message tool) the output names no job.
    result = run(env.adapter.standalone_send(PlatformConfig(), "devices", "Plain output"))
    assert result["success"]
    payload = device.open(env.relay.requests[0])
    # It isn't shown as a job's output, and carries no empty job id.
    assert (payload["k"], payload["t"], payload["b"], payload["g"]) == ("cron", "Hermes", "Plain output", "cron:")
    assert set(payload["ids"]) == {"run"} and payload["ids"]["run"].isdigit()
    assert payload["dk"] == "cron::" + payload["ids"]["run"] == result["message_id"]


def test_send_message_through_the_live_adapter_is_titled_hermes(env):
    device = Device("a")
    env.subscribe(device)
    env.hermes.jobs["j9"] = {"id": "j9", "name": "Nightly backup"}
    adapter = env.adapter.ConduitAdapter(PlatformConfig(enabled=True))
    # send_message passes no job id; cron's live lane always does.
    assert run(adapter.send("devices", "Hi from the agent", metadata=None)).success
    assert run(adapter.send("devices", "Done.", metadata={"job_id": "j9"})).success
    assert run(adapter.send("devices", "Done.", metadata={"job_id": "gone"})).success
    titles = [(p["t"], p["ids"].get("job")) for p in map(device.open, env.relay.requests)]
    assert titles == [("Hermes", None), ("Nightly backup", "j9"), ("", "gone")]


# -- adapter and API-server auth -------------------------------------------------

class _ApiServer:
    def __init__(self, key: str) -> None:
        self.key = key

    def _expected_api_key(self) -> str:
        return self.key


def _adapter(env, *, api_key: Optional[str] = None, runner: bool = True):
    adapter = env.adapter.ConduitAdapter(PlatformConfig(enabled=True))
    if runner:
        adapters = {Platform("api_server"): _ApiServer(api_key)} if api_key is not None else {}
        adapter.gateway_runner = types.SimpleNamespace(adapters=adapters)
    return adapter


def test_auth_accepts_the_api_server_key(env):
    adapter = _adapter(env, api_key=GOOD_KEY)
    assert run(adapter.verify_http_event_request(f"Bearer {GOOD_KEY}")) == (True, None)
    assert run(adapter.verify_http_event_request(f"bearer {GOOD_KEY}")) == (True, None)


@pytest.mark.parametrize("header", [
    "", None, "Bearer", f"Basic {GOOD_KEY}", f"Bearer {GOOD_KEY}x", f"Bearer {GOOD_KEY[:-1]}", "Bearer é" * 3,
])
def test_auth_rejects_bad_tokens(env, header):
    adapter = _adapter(env, api_key=GOOD_KEY)
    assert run(adapter.verify_http_event_request(header)) == (False, "conduit_auth_failed")


def test_auth_refuses_short_or_empty_keys(env):
    env.hermes.secrets["API_SERVER_KEY"] = GOOD_KEY
    for key in ("", "short", "x" * 15, " " * 20):
        adapter = _adapter(env, api_key=key)  # the API server's answer wins over the env fallback
        assert run(adapter.verify_http_event_request(f"Bearer {key}")) == (False, "conduit_api_key_unusable")
    assert run(_adapter(env, api_key="x" * 16).verify_http_event_request("Bearer " + "x" * 16)) == (True, None)


def test_auth_falls_back_to_the_scoped_key(env):
    env.hermes.secrets["API_SERVER_KEY"] = GOOD_KEY
    for adapter in (_adapter(env, runner=False), _adapter(env)):
        assert run(adapter.verify_http_event_request(f"Bearer {GOOD_KEY}")) == (True, None)
        assert run(adapter.verify_http_event_request("Bearer nope")) == (False, "conduit_auth_failed")
    env.hermes.secrets.clear()
    assert run(_adapter(env, runner=False).verify_http_event_request("Bearer ")) == (
        False, "conduit_api_key_unusable")


def test_auth_compares_in_constant_time(env, monkeypatch):
    calls = []
    real = env.adapter.hmac.compare_digest

    def spy(a, b):
        calls.append((type(a), type(b)))
        return real(a, b)

    monkeypatch.setattr(env.adapter.hmac, "compare_digest", spy)
    adapter = _adapter(env, api_key=GOOD_KEY)
    run(adapter.verify_http_event_request("Bearer wrong"))
    run(adapter.verify_http_event_request(f"Bearer {GOOD_KEY}"))
    assert calls == [(bytes, bytes), (bytes, bytes)]


def test_auth_fails_closed_when_the_key_lookup_breaks(env):
    adapter = _adapter(env)

    class Broken:
        def _expected_api_key(self):
            raise RuntimeError("boom")

    adapter.gateway_runner.adapters[Platform("api_server")] = Broken()
    assert run(adapter.verify_http_event_request(f"Bearer {GOOD_KEY}")) == (False, "conduit_auth_unavailable")


def test_dispatch_uses_the_adapter_profile_home(env, tmp_path):
    profile_home = tmp_path / "profile"
    profile_home.mkdir()
    env.hermes.home = profile_home
    adapter = _adapter(env, api_key=GOOD_KEY)  # built inside the profile's scope
    env.hermes.home = env.home
    assert run(adapter.dispatch_http_event({"op": "hello"}))["plugin"] == "conduit"
    device = Device("a")
    assert run(adapter.dispatch_http_event({"op": "subscribe", "sub": device.sub()})) == {"ok": True}
    assert (profile_home / "conduit_push" / "subscriptions.json").exists()
    assert not (env.home / "conduit_push").exists()


def test_adapter_basics(env):
    config = PlatformConfig(enabled=True)
    adapter = env.adapter.ConduitAdapter(config)
    assert config.gateway_restart_notification is False
    assert adapter.platform == Platform("conduit")
    assert adapter.splits_long_messages is True
    assert run(adapter.connect()) is True and adapter._running
    assert run(adapter.get_chat_info("devices"))["type"] == "dm"
    run(adapter.disconnect())
    assert not adapter._running


# -- registration ----------------------------------------------------------------

class _Ctx:
    def __init__(self) -> None:
        self.platforms = []
        self.hooks = []

    def register_platform(self, **kwargs: Any) -> None:
        self.platforms.append(kwargs)

    def register_hook(self, name: str, callback: Any) -> None:
        self.hooks.append((name, callback))


def test_register(env):
    ctx = _Ctx()
    env.plugin.register(ctx)
    [platform] = ctx.platforms
    assert platform["name"] == "conduit"
    assert platform["cron_deliver_env_var"] == "CONDUIT_HOME_CHANNEL"
    assert platform["standalone_sender_fn"] is env.adapter.standalone_send
    assert platform["check_fn"]() is True
    assert "is_connected" not in platform  # auto-enabled once its dependencies import
    assert isinstance(platform["adapter_factory"](PlatformConfig()), env.adapter.ConduitAdapter)
    assert platform["env_enablement_fn"]() == {"home_channel": {"chat_id": "devices", "name": "Conduit devices"}}
    env.hermes.secrets["CONDUIT_HOME_CHANNEL"] = "phones"
    assert platform["env_enablement_fn"]()["home_channel"]["chat_id"] == "phones"
    assert ctx.hooks == [("pre_llm_call", env.hooks.on_pre_llm_call),
                         ("post_llm_call", env.hooks.on_post_llm_call),
                         ("on_session_end", env.hooks.on_session_end),
                         ("on_human_input_request", env.hooks.on_human_input_request),
                         ("on_human_input_resolved", env.hooks.on_human_input_resolved)]


def test_manifests_agree():
    manifest = yaml.safe_load((PLUGIN_DIR / "plugin.yaml").read_text())
    dashboard = json.loads((PLUGIN_DIR / "dashboard" / "manifest.json").read_text())
    init = (PLUGIN_DIR / "__init__.py").read_text()
    assert manifest["name"] == dashboard["name"] == "conduit"
    assert manifest["kind"] == "platform"
    assert f'VERSION = "{manifest["version"]}"' in init
    assert dashboard["version"] == manifest["version"]
    assert dashboard["tab"]["hidden"] is True
    assert dashboard["api"] == "plugin_api.py"
    assert (PLUGIN_DIR / "dashboard" / dashboard["entry"]).is_file()
    assert set(manifest["provides_hooks"]) == {
        "pre_llm_call", "post_llm_call", "on_session_end", "on_human_input_request", "on_human_input_resolved"}


# -- dashboard routes --------------------------------------------------------------

@pytest.fixture
def dashboard(tmp_path, monkeypatch):
    """``plugin_api.py`` loaded the way the dashboard mounts it, with no gateway modules."""
    home = tmp_path / "home"
    home.mkdir()
    hermes = Hermes(home)
    for name, module in hermes.modules(gateway=False).items():
        monkeypatch.setitem(sys.modules, name, module)
    for name in [n for n in sys.modules if n == "gateway" or n.startswith("gateway.")]:
        monkeypatch.delitem(sys.modules, name)
    _evict("hermes_conduit_push_core")
    name = "hermes_dashboard_plugin_conduit"
    spec = importlib.util.spec_from_file_location(name, PLUGIN_DIR / "dashboard" / "plugin_api.py")
    module = importlib.util.module_from_spec(spec)
    monkeypatch.setitem(sys.modules, name, module)
    spec.loader.exec_module(module)
    yield types.SimpleNamespace(api=module, hermes=hermes, home=home)
    _evict("hermes_conduit_push_core")


def test_dashboard_routes(dashboard):
    api = dashboard.api
    assert set(api.router.routes) == {("GET", "/v1/hello"), ("POST", "/v1/events")}
    assert run(api.router.routes[("GET", "/v1/hello")]())["plugin"] == "conduit"
    status, body = api.handle_events(b'{"op": "hello"}', None)
    assert (status, body["version"]) == (200, "1.2.3")
    device = Device("a")
    status, body = api.handle_events(json.dumps({"op": "subscribe", "sub": device.sub()}).encode(), "current")
    assert (status, body) == (200, {"ok": True})
    assert (dashboard.home / "conduit_push" / "subscriptions.json").exists()
    assert not any(n == "gateway" or n.startswith("gateway.") for n in sys.modules)


def test_dashboard_profiles(dashboard, tmp_path):
    work = tmp_path / "profiles" / "work"
    work.mkdir(parents=True)
    dashboard.hermes.profiles["work"] = work
    device = Device("a")
    body = json.dumps({"op": "subscribe", "sub": device.sub()}).encode()
    assert dashboard.api.handle_events(body, "Work") == (200, {"ok": True})
    assert (work / "conduit_push" / "subscriptions.json").exists()
    assert not (dashboard.home / "conduit_push").exists()
    assert dashboard.api.handle_events(body, "nope") == (404, {"ok": False, "error": "unknown_profile"})
    assert dashboard.api.handle_events(body, "bad name!") == (400, {"ok": False, "error": "invalid_profile"})


class _StreamedRequest:
    """Starlette's Request as the events route uses it, counting chunks read."""

    def __init__(self, chunks, content_length=None) -> None:
        self.headers = {} if content_length is None else {"content-length": str(content_length)}
        self.chunks = list(chunks)
        self.read = 0

    async def stream(self):
        for chunk in self.chunks:
            self.read += 1
            yield chunk


def test_dashboard_refuses_large_bodies_while_reading(dashboard):
    route = dashboard.api.router.routes[("POST", "/v1/events")]
    declared = _StreamedRequest([b"{}"], content_length=10 ** 9)
    response = run(route(declared, profile=None))
    assert (response.status_code, response.content) == (413, {"ok": False, "error": "too_large"})
    assert declared.read == 0

    chunked = _StreamedRequest([b"x" * 4096] * 1000)  # 4 MB without a Content-Length
    response = run(route(chunked, profile=None))
    assert response.status_code == 413 and chunked.read == 5

    lying = _StreamedRequest([b"x" * 4096] * 1000, content_length=2)
    assert run(route(lying, profile=None)).status_code == 413 and lying.read == 5

    hello = _StreamedRequest([b'{"op": ', b'"hello"}'], content_length=15)
    response = run(route(hello, profile=None))
    assert (response.status_code, response.content["plugin"]) == (200, "conduit")

    at_limit = _StreamedRequest([b" " * (16384 - 15), b'{"op": "hello"}'], content_length="junk")
    assert run(route(at_limit, profile=None)).status_code == 200


def test_dashboard_body_cap_with_starlette(dashboard):
    requests = pytest.importorskip("starlette.requests")

    def request(chunks, headers=()):
        messages = [{"type": "http.request", "body": c, "more_body": i < len(chunks) - 1} for i, c in enumerate(chunks)]
        received = []

        async def receive():
            received.append(1)
            return messages[len(received) - 1]

        scope = {"type": "http", "method": "POST", "path": "/", "headers": list(headers), "query_string": b""}
        return requests.Request(scope, receive), received

    big, received = request([b"x" * 4096] * 1000)
    assert run(dashboard.api.read_capped(big)) is None and len(received) == 5
    declared, received = request([b"{}"], [(b"content-length", b"999999")])
    assert run(dashboard.api.read_capped(declared)) is None and received == []
    small, _ = request([b'{"op":', b'"hello"}'])
    assert run(dashboard.api.read_capped(small)) == b'{"op":"hello"}'


def test_dashboard_rejects_bad_bodies(dashboard):
    api = dashboard.api
    assert api.handle_events(b"x" * 20000, None) == (413, {"ok": False, "error": "too_large"})
    assert api.handle_events(b"{nope", None) == (400, {"ok": False, "error": "invalid_json"})
    assert api.handle_events(b"\xff", None) == (400, {"ok": False, "error": "invalid_json"})
    assert api.handle_events(b"[1]", None) == (400, {"ok": False, "error": "invalid_request"})


# -- shared library copy ---------------------------------------------------------

def _load_sync():
    spec = importlib.util.spec_from_file_location("hermes_sync_under_test", HERMES_DIR / "sync.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_sync_copy_is_current():
    assert _load_sync().stale() == []
    result = subprocess.run(
        [sys.executable, str(HERMES_DIR / "sync.py"), "--check"], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr


def test_sync_detects_and_fixes_drift(tmp_path):
    sync = _load_sync()
    source, target = tmp_path / "src", tmp_path / "dst"
    source.mkdir()
    (source / "a.py").write_text("A = 1\n")
    (source / "b.py").write_text("B = 1\n")
    assert sync.stale(source, target) == ["a.py", "b.py"]
    assert sync.sync(source, target) == ["a.py", "b.py"]
    assert sync.stale(source, target) == []
    (target / "a.py").write_text("A = 2\n")
    (target / "extra.py").write_text("")
    assert sync.stale(source, target) == ["a.py", "extra.py"]
    sync.sync(source, target)
    assert sorted(p.name for p in target.iterdir()) == ["a.py", "b.py"]
    assert (target / "a.py").read_text() == "A = 1\n"


# -- unwatch ----------------------------------------------------------------------

def test_unwatch_ends_that_sessions_watch_and_no_other(env):
    device = Device("a")
    env.subscribe(device)
    for session in ("api-1", "api-2"):
        assert env.op({"op": "watch", "session_id": session, "ttl": 600})["ok"]
    assert env.op({"op": "unwatch", "session_id": "api-1"}) == {"ok": True, "ended": 1}
    _turn(env, platform="api_server", session="api-1")
    assert env.relay.requests == []
    _turn(env, platform="api_server", session="api-2")
    [request] = env.relay.requests
    assert device.open(request)["ids"]["session"] == "api-2"


def test_unwatch_of_a_session_nobody_watches_is_fine(env):
    assert env.op({"op": "unwatch", "session_id": "never-watched"}) == {"ok": True, "ended": 0}
    for bad in (None, "", "has space", "x" * 300, 7):
        assert env.op({"op": "unwatch", "session_id": bad}) == {"ok": False, "error": "invalid_session_id"}


def test_a_watch_after_an_unwatch_pushes_again(env):
    device = Device("a")
    env.subscribe(device)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ok"]
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-1")
    assert len(env.relay.requests) == 1


def test_unwatch_ends_the_watches_a_reply_would_match_through_its_lineage(env):
    # A reply in a compressed chat's newest session is matched to a watch on any session it continues:
    # unwatching the session the app knows ends those too.
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, _compressed_chain(3))
    for session in ("api-0", "api-2"):
        assert env.op({"op": "watch", "session_id": session, "ttl": 600})["ok"]
    assert env.op({"op": "unwatch", "session_id": "api-2"}) == {"ok": True, "ended": 2}
    _turn(env, platform="api_server", session="api-2")
    _turn(env, platform="api_server", session="api-1", turn="api-1:task:t2")
    assert env.relay.requests == []


def test_unwatch_ends_nothing_when_the_lineage_cant_be_read_to_the_end(env, monkeypatch):
    # An ancestor's watch it missed would still push the call's replies: the caller must not take it
    # as done.
    env.subscribe(Device("a"))
    _make_lineage_db(env.home, _compressed_chain(3))
    for session in ("api-0", "api-2"):
        assert env.op({"op": "watch", "session_id": session, "ttl": 600})["ok"]
    monkeypatch.setattr(env.hooks, "LINEAGE_BUDGET", -1.0)
    assert env.op({"op": "unwatch", "session_id": "api-2"}) == {"ok": False, "error": "lineage_unavailable"}
    assert env.store.Store(env.home).watched() == {"api-0", "api-2"}


class _HeldDispatcher:
    """Queues sends until ``run``, as busy send threads would."""

    def __init__(self) -> None:
        self.queued: list = []

    def submit(self, fn: Any, *args: Any) -> bool:
        self.queued.append((fn, args))
        return True

    def run(self) -> None:
        for fn, args in self.queued:
            fn(*args)
        self.queued = []

    def join(self) -> None:
        pass


def test_a_reply_that_ended_before_the_unwatch_still_pushes(env, monkeypatch):
    # The send runs on its own thread: the app's unwatch, sent once it saw the reply end, can land
    # before the send. The reply that ended first was decided then; the call's reply after it was not.
    held = _HeldDispatcher()
    monkeypatch.setattr(env.hooks, "dispatcher", held)
    device = Device("a")
    env.subscribe(device)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-1", turn="api-1:task:typed")
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ok"]
    _turn(env, platform="api_server", session="api-1", turn="api-1:task:spoken")
    held.run()
    [request] = env.relay.requests
    assert device.open(request)["ids"]["turn"] == "api-1:task:typed"


def test_a_spoken_reply_still_queued_when_the_chat_is_watched_again_pushes_nothing(env, monkeypatch):
    # Busy send threads hold the call's reply until the next typed turn watches the chat again: it was
    # decided as its turn ended, not by that later watch.
    held = _HeldDispatcher()
    monkeypatch.setattr(env.hooks, "dispatcher", held)
    device = Device("a")
    env.subscribe(device)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ok"]
    _turn(env, platform="api_server", session="api-1", turn="api-1:task:spoken")
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _turn(env, platform="api_server", session="api-1", turn="api-1:task:typed")
    held.run()
    [request] = env.relay.requests
    assert device.open(request)["ids"]["turn"] == "api-1:task:typed"


def test_a_prompt_that_comes_due_after_the_unwatch_pushes_nothing(env, later):
    env.subscribe(Device("wants", events=["waiting"]))
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _ask(env, platform="api_server", session="api-1")
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ok"]
    later.run_due(env)
    assert env.relay.requests == []


def test_a_prompt_due_before_the_unwatch_still_pushes_from_a_busy_lane(env, later, monkeypatch):
    # A first push is decided as its prompt comes due: a later unwatch doesn't take it back.
    held = _HeldDispatcher()
    monkeypatch.setattr(env.hooks, "waiting_dispatcher", held)
    device = Device("wants", events=["waiting"])
    env.subscribe(device)
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    _ask(env, platform="api_server", session="api-1", request="req-1")
    _ask(env, platform="api_server", session="api-1", request="req-2")
    later.fire()
    assert env.op({"op": "unwatch", "session_id": "api-1"})["ok"]
    env.hooks.on_human_input_resolved(request_id="req-2")
    held.run()
    [request] = env.relay.requests
    assert device.open(request)["dk"] == "hermes:api-1:waiting:req-1"


@pytest.mark.parametrize("host", ["phone", "mac"])
def test_a_mobile_sessions_typed_reply_still_pushes_after_a_call(env, host):
    # A dashboard without a session authority runs Conduit's chats as `mobile` sessions, which push with
    # no watch. After a call's unwatch the phone watches its next typed turn and the Mac sends nothing;
    # either way the typed reply pushes, and so did the call's.
    device = Device("a")
    env.subscribe(device)
    assert env.op({"op": "unwatch", "session_id": "m-1"}) == {"ok": True, "ended": 0}
    _turn(env, platform="mobile", session="m-1", turn="m-1:task:spoken")
    if host == "phone":
        assert env.op({"op": "watch", "session_id": "m-1", "ttl": 600})["ok"]
    _turn(env, platform="mobile", session="m-1", turn="m-1:task:typed")
    assert [device.open(r)["ids"]["turn"] for r in env.relay.requests] == [
        "m-1:task:spoken", "m-1:task:typed"]


def test_an_unwatch_that_ends_nothing_leaves_the_watches_file_as_it_was(env):
    store_dir = env.home / env.store.DIR_NAME
    store_dir.mkdir(mode=0o700)
    written = json.dumps({"v": 1, "watches": {"api-1": time.time() + 600}}, indent=2)
    (store_dir / env.store.WATCHES).write_text(written)
    assert env.op({"op": "unwatch", "session_id": "api-2"}) == {"ok": True, "ended": 0}
    assert (store_dir / env.store.WATCHES).read_text() == written


@pytest.mark.parametrize("request_", [
    {"op": "unwatch", "session_id": "api-1"},
    {"op": "watch", "session_id": "api-2", "ttl": 600},
])
def test_a_watches_file_that_cant_be_read_is_never_replaced(env, monkeypatch, request_):
    # An unreadable file read as empty would replace every other chat's watch.
    assert env.op({"op": "watch", "session_id": "api-1", "ttl": 600})["ok"]
    path = env.home / env.store.DIR_NAME / env.store.WATCHES
    before = path.read_text()
    real = Path.read_text

    def failing(self, *args, **kwargs):
        if self == path:
            raise PermissionError("denied")
        return real(self, *args, **kwargs)

    monkeypatch.setattr(Path, "read_text", failing)
    assert env.op(request_) == {"ok": False, "error": "internal"}
    monkeypatch.setattr(Path, "read_text", real)
    assert path.read_text() == before
