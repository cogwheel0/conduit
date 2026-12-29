"""Tests for the generated Open WebUI "Conduit Push" Event function.

The function is loaded from the generated file the way Open WebUI loads it,
against in-memory stand-ins for the Open WebUI internals it uses and for
aiohttp. Every captured push is decrypted with the device's private key.
"""

import ast
import asyncio
import copy
import gzip
import inspect
import json
import logging
import os
import re
import selectors
import socket
import sqlite3
import subprocess
import sys
import time
import types
from contextlib import asynccontextmanager, closing
from email.utils import formatdate
from pathlib import Path
from types import SimpleNamespace

import pytest
from cryptography.hazmat.primitives.asymmetric import ec

from conduit_webpush import webpush as wp

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "server-plugins" / "openwebui" / "build.py"
BUILT = ROOT / "server-plugins" / "openwebui" / "conduit_push.py"
ASSET = ROOT / "assets" / "server_plugins" / "openwebui_conduit_push.py.gz"
LIBRARY = ROOT / "server-plugins" / "common" / "conduit_webpush"
FID = "conduit_push"
DAY = 86400


# Devices and the fake server


class Device:
    """A phone: its own key pair, auth secret, sid and endpoint."""

    def __init__(self, host="relay.example", did=None, events=None, origin=None, seen=None, test=None, **extra):
        key = ec.generate_private_key(ec.SECP256R1())
        self.private = wp.private_bytes(key)
        self.auth = os.urandom(16)
        self.sid = wp.b64u_encode(os.urandom(16))
        self.endpoint = "https://%s/v1/push/%s" % (host, wp.b64u_encode(os.urandom(24)))
        self.entry = {
            "sid": self.sid,
            "did": did or wp.b64u_encode(os.urandom(8)),
            "endpoint": self.endpoint,
            "p256dh": wp.b64u_encode(wp.public_bytes_of(key)),
            "auth": wp.b64u_encode(self.auth),
            "events": list(events) if events is not None else ["reply", "reply_failed", "channel"],
            "origin": origin or "conduit",
            "label": "Phone",
            "platform": "ios",
            "proto": 1,
            "seen": int(time.time()) if seen is None else seen,
        }
        if test is not None:
            self.entry["test"] = test
        self.entry.update(extra)

    def open(self, post):
        """Decrypts a captured push the way the device does."""
        return json.loads(wp.decrypt(post.body, self.private, self.auth))


class Headers(dict):
    """Case-insensitive like Starlette's request headers."""

    def __init__(self, values):
        super().__init__({key.lower(): value for key, value in values.items()})

    def get(self, key, default=None):
        return super().get(key.lower(), default)


def request(agent):
    return SimpleNamespace(headers=Headers({"User-Agent": agent} if agent else {}))


class World:
    def __init__(self):
        self.valves = {}
        self.encrypted = set()
        self.names = {}
        self.archived = set()
        # Called after each read of users, as an account archived meanwhile.
        self.after_user_read = None
        self.channels = {}
        self.members = {}
        self.messages = {}
        self.access = {}
        self.titles = {}
        self.automations = {}
        self.blocked_hosts = set()
        self.dns = {}  # host -> addresses; any other name resolves to a public address
        self.validated = []
        self.responses = {}
        self.posts = []
        self.sessions = []
        self.writes = []
        self.fail = set()
        self.gate = None
        self.calls = []
        self.clock = 0.0  # Monotonic seconds, which only waiting moves (`Clock`).
        self.takes = {}  # endpoint -> the seconds it takes to answer
        self.posted = asyncio.Event()  # Set by each post.
        self.after_read = {}  # nth valves read -> what happens right after it

    def subscribe(self, user_id, *devices, status=None, raw=None):
        entries = raw if raw is not None else [device.entry for device in devices]
        self.valves[user_id] = {"subscriptions": json.dumps(entries), "status": json.dumps(status or {})}

    def stored(self, user_id):
        return json.loads(self.valves[user_id]["subscriptions"])

    def status(self, user_id):
        return json.loads(self.valves[user_id]["status"])

    def posts_to(self, device):
        return [post for post in self.posts if post.url == device.endpoint]


class Clock(selectors.SelectSelector):
    """Lets the fake clock run: when nothing is ready, the loop's next timer is due."""

    def __init__(self, world):
        super().__init__()
        self.world = world

    def select(self, timeout=None):
        ready = super().select(0)
        if not ready and timeout is None:
            raise AssertionError("everything waits for something that never happens")
        if not ready:
            self.world.clock += max(timeout, 0)
        return ready


class Session:
    def __init__(self, world, safe):
        self.world = world
        self.safe = safe
        self.closed = False
        world.sessions.append(self)

    def post(self, url, data=None, headers=None, timeout=None, allow_redirects=True, ssl=None):
        return _Post(self, url, data, headers, timeout, allow_redirects, ssl)

    async def close(self):
        self.closed = True


class _Post:
    def __init__(self, session, url, data, headers, timeout, allow_redirects, ssl):
        self.session = session
        self.record = SimpleNamespace(
            url=url, body=data, headers=headers, safe=session.safe,
            timeout=timeout.total, allow_redirects=allow_redirects, ssl=ssl,
        )

    async def __aenter__(self):
        world = self.session.world
        world.posts.append(self.record)
        world.posted.set()
        if world.gate is not None:
            await world.gate.wait()
        takes = world.takes.get(self.record.url, 0)
        await asyncio.sleep(min(takes, self.record.timeout))
        if takes > self.record.timeout:
            raise asyncio.TimeoutError()
        outcome = world.responses.get(self.record.url, 201)
        if callable(outcome):
            outcome = outcome()
        if isinstance(outcome, BaseException):
            raise outcome
        status, headers = outcome if isinstance(outcome, tuple) else (outcome, {})
        return SimpleNamespace(status=status, headers=headers)

    async def __aexit__(self, *exc):
        return False


def _install(monkeypatch, world, real_aiohttp=False):
    """Puts stand-ins for the Open WebUI modules the function imports into sys.modules.

    Unless `real_aiohttp`, aiohttp and DNS are faked too.
    """

    def module(name, **attrs):
        mod = types.ModuleType(name)
        mod.__dict__.update(attrs)
        monkeypatch.setitem(sys.modules, name, mod)
        return mod

    def check(name):
        world.calls.append(name)
        if name in world.fail:
            raise RuntimeError("database is down: " + name)

    class Functions:
        async def get_user_valves_by_id_and_user_id(self, id, user_id, db=None):
            check("get_user_valves")
            assert id == FID
            found = copy.deepcopy(world.valves.get(user_id, {}))
            # Something else writing right after this read, e.g. the app over REST.
            after = world.after_read.pop(world.calls.count("get_user_valves"), None)
            if after is not None:
                after()
            return found

        async def update_user_valves_by_id_and_user_id(self, id, user_id, valves, db=None):
            check("update_user_valves")
            world.writes.append((user_id, copy.deepcopy(valves)))
            world.valves[user_id] = copy.deepcopy(valves)
            return valves

    class Settings:
        def __init__(self, data):
            self.data = data

        def model_dump(self):
            return copy.deepcopy(self.data)

    class Users:
        async def get_user_by_id(self, id, db=None):
            check("get_user")
            user = SimpleNamespace(
                id=id,
                name=world.names.get(id, id),
                archived_at=1767225600 if id in world.archived else None,
            )
            if world.after_user_read:
                world.after_user_read()
            return user

        async def get_users_by_user_ids(self, user_ids, db=None):
            check("get_users")
            users = []
            for uid in user_ids:
                stored = world.valves.get(uid)
                if uid in world.encrypted and stored is not None:
                    stored = "enc:" + json.dumps(stored)
                settings = Settings({"ui": {}, "functions": {"valves": {FID: stored}}}) if stored else None
                users.append(
                    SimpleNamespace(
                        id=uid,
                        name=world.names.get(uid, uid),
                        settings=settings,
                        archived_at=1767225600 if uid in world.archived else None,
                    )
                )
            if world.after_user_read:
                world.after_user_read()
            return users

    class Channels:
        async def get_channel_by_id(self, id, db=None):
            check("get_channel")
            channel = world.channels.get(id)
            return SimpleNamespace(**channel) if channel else None

        async def get_members_by_channel_id(self, channel_id, db=None):
            check("get_members")
            return [SimpleNamespace(**member) for member in world.members.get(channel_id, [])]

    class Messages:
        async def get_message_by_id(self, id, include_thread_replies=True, db=None):
            check("get_message")
            message = world.messages.get(id)
            return SimpleNamespace(**message) if message else None

    class Automations:
        async def get_by_id(self, id, db=None):
            check("get_automation")
            automation = world.automations.get(id)
            return SimpleNamespace(**automation) if automation else None

    class Chats:
        async def get_chat_title_by_id(self, id):
            check("get_chat_title")
            return world.titles.get(id)

    async def get_channel_users_with_access(channel, permission="read", db=None):
        check("access")
        assert permission == "read"
        return [SimpleNamespace(id=uid) for uid in world.access.get(channel.id, ())]

    def validate_url(url):
        world.validated.append(url)
        host = url.split("/")[2]
        # A name it can't resolve gets the same answer, unless local fetch is on.
        if host in world.blocked_hosts or world.dns.get(host) == []:
            raise ValueError("Oops! The URL you provided is invalid.")
        return True

    def decrypt_valves(value):
        return json.loads(value[4:]) if isinstance(value, str) and value.startswith("enc:") else {}

    class ClientTimeout:
        def __init__(self, total=None):
            self.total = total

    for name in ("open_webui", "open_webui.models", "open_webui.routers", "open_webui.retrieval",
                 "open_webui.retrieval.web", "open_webui.utils"):
        module(name)
    module("open_webui.models.functions", Functions=Functions())
    module("open_webui.models.users", Users=Users())
    module("open_webui.models.channels", Channels=Channels())
    module("open_webui.models.messages", Messages=Messages())
    module("open_webui.models.chats", Chats=Chats())
    module("open_webui.models.automations", Automations=Automations())
    module("open_webui.routers.channels", get_channel_users_with_access=get_channel_users_with_access)
    # The function must not rely on Open WebUI's SSRF-safe session, so none is offered.
    module("open_webui.retrieval.web.utils", validate_url=validate_url)
    module("open_webui.utils.valves", decrypt_valves=decrypt_valves)
    module("open_webui.env", AIOHTTP_CLIENT_SESSION_SSL=True)
    if real_aiohttp:
        return

    class TCPConnector:
        def __init__(self, **kwargs):
            self.kwargs = kwargs

    module("aiohttp.abc", AbstractResolver=object)
    module(
        "aiohttp",
        # A session is "safe" when it connects through the function's public-only connector.
        ClientSession=lambda trust_env=False, connector=None, **kw: Session(world, safe=connector is not None),
        ClientTimeout=ClientTimeout,
        ClientError=type("ClientError", (Exception,), {}),
        TCPConnector=TCPConnector,
        ThreadedResolver=object,
    )

    def getaddrinfo(host, port, *args, **kwargs):
        if host not in world.dns:
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))]
        if not world.dns[host]:
            raise socket.gaierror("no such host")
        return [(socket.AF_INET6 if ":" in a else socket.AF_INET, socket.SOCK_STREAM, 6, "", (a, port))
                for a in world.dns[host]]

    monkeypatch.setattr(socket, "getaddrinfo", getaddrinfo)


def load_function(monkeypatch):
    """Loads the generated file the way open_webui.utils.plugin.load_function_module_by_id does."""
    content = BUILT.read_text(encoding="utf-8")
    module = types.ModuleType("function_" + FID)
    monkeypatch.setitem(sys.modules, module.__name__, module)
    exec(content, module.__dict__)
    return module


@pytest.fixture
def world(monkeypatch):
    world = World()
    _install(monkeypatch, world)
    return world


@pytest.fixture
def plugin(monkeypatch, world):
    module = load_function(monkeypatch)
    world.locked_write = getattr(module, "_update_user_valves_locked", None)

    async def locked_write(function_id, user_id, change):
        # Open WebUI's row lock, faked: the change applies to what is stored
        # now, with nothing landing between its read and its write.
        check = world.calls.append
        check("update_user_valves")
        if "update_user_valves" in world.fail:
            raise RuntimeError("database is down: update_user_valves")
        assert function_id == FID
        if user_id not in world.valves:
            return False
        changed = change(copy.deepcopy(world.valves[user_id]))
        if changed is None:
            return False
        world.writes.append((user_id, copy.deepcopy(changed)))
        world.valves[user_id] = copy.deepcopy(changed)
        return True

    monkeypatch.setattr(module, "_update_user_valves_locked", locked_write, raising=False)

    def run(main):
        def loop():
            made = asyncio.SelectorEventLoop(Clock(world))
            made.time = lambda: world.clock
            return made

        with asyncio.Runner(loop_factory=loop) as runner:
            return runner.run(main)

    async def to_thread(function, *args):
        return function(*args)

    monkeypatch.setattr(asyncio, "run", run)
    monkeypatch.setattr(asyncio, "to_thread", to_thread)
    monkeypatch.setattr(module, "time", SimpleNamespace(time=time.time, monotonic=lambda: world.clock))
    return module


@pytest.fixture
def fn(plugin):
    return plugin.Event()


def dispatch(fn, name, data=None, actor=None, subject=None, req=None, admin=None, fid=FID):
    """Calls the handler the way open_webui.events.dispatch_event_functions does, then waits for sends."""
    resource, _, operation = name.rpartition(".")
    event = {
        "schema": "0.11.4", "id": "evt", "event": name, "resource": resource, "operation": operation,
        "created_at": int(time.time()), "instance_id": None, "version": "0.11.4", "source": "api",
        "actor": actor, "subject": subject, "data": data or {}, "message": None,
    }
    fn.valves = fn.Valves(**(admin or {}))
    extra = {
        "event": event, "__id__": fid, "__event__": SimpleNamespace(**event), "__event_id__": "evt",
        "__event_name__": name, "__app__": SimpleNamespace(), "__request__": req,
    }
    params = inspect.signature(fn.event).parameters
    takes_kwargs = any(p.kind == inspect.Parameter.VAR_KEYWORD for p in params.values())
    args = {key: value for key, value in extra.items() if takes_kwargs or key in params}

    async def run():
        await fn.event(**args)
        await fn._wait_idle()

    asyncio.run(run())


def finished(user="u1", chat="c1", msg="m1", title="Trip ideas", message="Here are **three** routes.", req=None, **kw):
    data = {"user_id": user, "chat_id": chat, "message_id": msg, "model_id": "gpt", "title": title,
            "url": "/c/" + chat, "message": message}
    return dict(name="chat.finished", data=data, actor={"id": user, "name": "U", "type": "user"},
                subject={"type": "chat", "id": chat}, req=req, **kw)


def failed(user="u1", chat="c1", msg="m1", req=None, **kw):
    data = {"user_id": user, "chat_id": chat, "message_id": msg, "model_id": "gpt",
            "url": "/c/" + chat, "message": "Upstream said 500 with secret details"}
    return dict(name="chat.failed", data=data, actor={"id": user, "name": "U", "type": "user"},
                subject={"type": "chat", "id": chat}, req=req, **kw)


def valves_updated(user="u1", fid=FID, scope="user"):
    data = {"scope": scope} if scope else {}
    return dict(name="function.valves_updated", data=data, actor={"id": user, "name": "U", "type": "user"},
                subject={"type": "function", "id": fid})


def assert_push(device, post, kind, dk, ttl):
    assert len(post.body) in (wp.HEADER_LEN + bucket for bucket in wp.BUCKETS)
    assert post.headers["Content-Encoding"] == "aes128gcm"
    assert post.headers["Content-Type"] == "application/octet-stream"
    assert post.headers["TTL"] == str(ttl)
    assert post.headers["Urgency"] == ("normal" if kind in ("cron", "cron_failed") else "high")
    assert post.headers["Topic"] == wp.topic(device.auth, dk)
    assert post.allow_redirects is False
    payload = device.open(post)
    assert payload["v"] == 1 and payload["k"] == kind and payload["src"] == "owui"
    assert payload["dk"] == dk
    assert abs(payload["ts"] - time.time()) < 60
    return payload


# The generated file


def owui_frontmatter(content):
    """Copy of open_webui/utils/plugin.py extract_frontmatter (0.11.4)."""
    frontmatter = {}
    lines = content.splitlines()
    if len(lines) < 1 or lines[0].strip() != '"""':
        return {}
    pattern = re.compile(r"^\s*([a-z_]+):\s*(.*)\s*$", re.IGNORECASE)
    for line in lines[1:]:
        if '"""' in line:
            break
        match = pattern.match(line)
        if match:
            key, value = match.groups()
            frontmatter[key.strip()] = value.strip()
    return frontmatter


def test_frontmatter_becomes_the_manifest():
    manifest = owui_frontmatter(BUILT.read_text(encoding="utf-8"))
    assert set(manifest) == {
        "title", "author", "author_url", "version", "required_open_webui_version",
        "license", "description", "conduit_protocol",
    }
    assert manifest["title"] == "Conduit Push"
    assert manifest["version"] == "1.5.4"
    assert manifest["required_open_webui_version"] == "0.11.0"
    assert manifest["conduit_protocol"] == "1"
    assert manifest["license"] == "GPL-3.0"


def test_generated_copies_match_and_inline_the_library_verbatim():
    content = BUILT.read_text(encoding="utf-8")
    assert gzip.decompress(ASSET.read_bytes()).decode("utf-8") == content
    sources = None
    for node in ast.parse(content).body:
        if isinstance(node, ast.Assign) and getattr(node.targets[0], "id", "") == "_CONDUIT_WEBPUSH_SOURCES":
            sources = ast.literal_eval(node.value)
    assert sources == {
        name: (LIBRARY / (name + ".py")).read_text(encoding="utf-8") for name in ("webpush", "payload")
    }
    # open_webui.utils.plugin.replace_imports rewrites these anywhere in the source.
    for needle in ("from utils", "from apps", "from main", "from config"):
        assert needle not in content


def test_build_check_passes():
    result = subprocess.run([sys.executable, str(BUILD), "--check"], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr


def test_loads_as_an_event_function(plugin, fn):
    # open_webui.utils.plugin picks the type by class name, Pipe/Filter/Action first.
    assert not any(hasattr(plugin, name) for name in ("Pipe", "Filter", "Action"))
    assert isinstance(fn, plugin.Event)
    assert fn.valves.model_dump() == {
        "allow_private_endpoints": False, "extra_allowed_hosts": "", "max_subscriptions_per_user": 10,
        "timeout_s": 5, "max_channel_recipients": 500,
    }
    user = fn.UserValves()
    assert user.subscriptions == "[]" and user.status == "{}"
    assert fn.UserValves.model_json_schema()["properties"]["subscriptions"]["description"] == (
        "Managed by Conduit. Do not edit."
    )
    # The library runs from private modules, not from the shared package.
    assert plugin.webpush.__name__ == "function_conduit_push._conduit_webpush.webpush"
    assert plugin.cp.webpush is plugin.webpush


# Replies


def test_reply_from_conduit_reaches_every_subscribed_device(world, fn):
    phone, tablet = Device(), Device(origin="any")
    world.subscribe("u1", phone, tablet)
    dispatch(fn, **finished(req=request("Conduit/2.4.1 (iOS)")))
    assert len(world.posts) == 2
    for device in (phone, tablet):
        (post,) = world.posts_to(device)
        payload = assert_push(device, post, "reply", "chat:c1:m1", 86400)
        assert payload["ids"] == {"chat": "c1", "msg": "m1"}
        assert payload["t"] == "Trip ideas"
        assert payload["b"] == "Here are three routes."
        assert payload["g"] == "chat:c1"
        assert "n" not in payload and "a" not in payload
        assert post.safe is True and post.timeout == 5 and post.ssl is True
    assert all(session.closed for session in world.sessions)


@pytest.mark.parametrize("agent", ["Conduit", " Conduit/2.4.1 "])
def test_reply_from_conduit_before_and_after_it_knows_its_version(world, fn, agent):
    phone = Device()
    world.subscribe("u1", phone)
    dispatch(fn, **finished(req=request(agent)))
    assert [post.url for post in world.posts] == [phone.endpoint]


@pytest.mark.parametrize(
    "req",
    [request("Mozilla/5.0"), request("conduit/2.4.1"), request("Conduitx/1"), request(""), None],
)
def test_reply_from_other_clients_only_reaches_any_origin(world, fn, req):
    phone, tablet = Device(), Device(origin="any")
    world.subscribe("u1", phone, tablet)
    dispatch(fn, **finished(req=req))
    assert [post.url for post in world.posts] == [tablet.endpoint]


def test_events_filter_and_failed_replies(world, fn):
    channels_only = Device(events=["channel"], origin="any")
    replies_only = Device(events=["reply"], origin="any")
    failures_only = Device(events=["reply_failed"], origin="any")
    world.subscribe("u1", channels_only, replies_only, failures_only)
    world.titles["c1"] = "Trip ideas"

    dispatch(fn, **finished())
    assert [post.url for post in world.posts] == [replies_only.endpoint]

    world.posts.clear()
    dispatch(fn, **failed())
    (post,) = world.posts
    assert post.url == failures_only.endpoint
    payload = assert_push(failures_only, post, "reply_failed", "chat:c1:m1", 86400)
    assert payload["t"] == "Trip ideas" and payload["b"] == ""
    assert payload["ids"] == {"chat": "c1", "msg": "m1"} and payload["g"] == "chat:c1"


def test_replies_under_the_names_open_webui_0_14_gives_them(world, fn):
    replies_only = Device(events=["reply"], origin="any")
    failures_only = Device(events=["reply_failed"], origin="any")
    world.subscribe("u1", replies_only, failures_only)

    dispatch(fn, **{**finished(), "name": "chat.response_completed"})
    (post,) = world.posts
    assert_push(replies_only, post, "reply", "chat:c1:m1", 86400)

    world.posts.clear()
    dispatch(fn, **{**failed(), "name": "chat.response_failed"})
    (post,) = world.posts
    assert_push(failures_only, post, "reply_failed", "chat:c1:m1", 86400)


def test_reply_preview_hides_reasoning_even_when_cut_short(world, fn):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    dispatch(fn, **finished(message="<think>plan the answer</think>\n\n# Routes\n\nTake the [coast](https://x.y) road."))
    # Open WebUI cuts event strings at 1000 characters and appends "...".
    dispatch(fn, **finished(msg="m2", message=("<think>" + "secret reasoning " * 80)[:1000] + "..."))
    dispatch(fn, **finished(msg="m3", message=("word " * 300)[:1000] + "..."))
    first, second, third = (phone.open(post) for post in world.posts)
    assert first["b"] == "Routes Take the coast road."
    assert second["b"] == ""
    assert len(third["b"]) == 200 and third["b"].endswith("…")


def test_replies_for_users_without_subscriptions_send_nothing(world, fn):
    dispatch(fn, **finished())
    assert world.posts == [] and world.writes == []


# Scheduled tasks (Open WebUI automations)


def automation_world(world, *devices, owner="u1",
                     events=("reply", "reply_failed", "channel", "cron", "cron_failed")):
    world.automations["auto1"] = {"id": "auto1", "user_id": owner, "name": "Morning digest"}
    for device in devices:
        device.entry["events"] = list(events)
    world.subscribe(owner, *devices)


def ran(name="automation.run_completed", automation="auto1", data=None, actor_id="u1"):
    return dict(name=name, data=data if data is not None else {"name": "Morning digest", "chat_id": "c9"},
                actor={"id": actor_id, "name": "U", "type": "user"}, subject={"type": "automation", "id": automation})


def test_a_finished_scheduled_task_reaches_its_owners_devices_that_list_cron(world, fn):
    phone, tablet = Device(), Device()
    automation_world(world, phone)
    tablet.entry["events"] = ["reply", "channel"]
    world.subscribe("u1", phone, tablet)
    dispatch(fn, **ran())
    (post,) = world.posts
    payload = assert_push(phone, post, "cron", "cron:auto1:evt", 259200)
    assert payload["src"] == "owui"
    assert payload["ids"] == {"job": "auto1", "run": "evt"}
    assert payload["t"] == "Morning digest" and payload["b"] == ""
    assert payload["g"] == "cron:auto1"


def test_a_scheduled_task_notifies_its_owner_whoever_ran_it(world, fn):
    owner, other = Device(), Device()
    automation_world(world, other, owner="u2")
    automation_world(world, owner, owner="u1")
    # Run by hand by someone it was shared with, or through its webhook.
    dispatch(fn, **ran(actor_id="u2"))
    assert [post.url for post in world.posts] == [owner.endpoint]


def test_a_scheduled_task_needs_cron_on_the_device_and_a_known_task(world, fn):
    phone = Device()
    automation_world(world, phone, events=("reply", "reply_failed", "channel"))
    dispatch(fn, **ran())
    assert world.posts == []

    automation_world(world, phone)
    dispatch(fn, **ran(automation="gone"))
    assert world.posts == []


def task_failed(automation="auto1", run_id="r1", actor_id="u2"):
    return ran(name="automation.run_failed", automation=automation, actor_id=actor_id,
               data={"name": "Morning digest", "error": "Upstream said 500 with secret details",
                     "user_id": "u1", "run_id": run_id, "message": "Morning digest: secret details"})


def test_a_failed_scheduled_task_reaches_its_owners_devices_that_list_cron_failed(world, fn):
    phone, tablet = Device(), Device()
    automation_world(world, phone)
    tablet.entry["events"] = ["reply", "cron"]
    world.subscribe("u1", phone, tablet)
    # Whoever ran it, the owner hears of it.
    dispatch(fn, **task_failed())
    (post,) = world.posts
    payload = assert_push(phone, post, "cron_failed", "cron:auto1:r1", 259200)
    assert payload["ids"] == {"job": "auto1", "run": "r1"}
    assert payload["g"] == "cron:auto1"
    # The task's name, and nothing of its error.
    assert payload["t"] == "Morning digest" and payload["b"] == ""
    assert "secret" not in json.dumps(payload)


def test_a_failed_scheduled_task_needs_a_known_task(world, fn):
    phone = Device()
    automation_world(world, phone)
    dispatch(fn, **task_failed(automation="gone"))
    assert world.posts == []


# Calendar alerts


def alerted(name="calendar.alert_triggered", owner="u1", start=1791320967123456789):
    return dict(name=name, actor={"id": "system", "type": "system"},
                subject={"type": "calendar.event", "id": "ev1"},
                data={"event_id": "ev1", "title": "Design review", "description": "Bring the Q3 numbers",
                      "start_at": start, "minutes_until": 10, "calendar_id": "cal1", "location": "Room 4",
                      "user_id": owner, "starts_in": "in 10 min", "message": "Design review: starting in 10 min"})


def test_a_calendar_alert_reaches_its_owners_devices_that_list_calendar(world, fn):
    phone, tablet, other = Device(), Device(), Device()
    phone.entry["events"] = ["reply", "calendar"]
    tablet.entry["events"] = ["reply", "cron"]
    other.entry["events"] = ["calendar"]
    world.subscribe("u1", phone, tablet)
    world.subscribe("u2", other)
    # 0.14 names the event calendar.alert_triggered; 0.11 to 0.13 calendar.alert.
    for name, start in (("calendar.alert_triggered", 1791320967123456789), ("calendar.alert", 1791407367000000000)):
        world.posts.clear()
        dispatch(fn, **alerted(name=name, start=start))
        (post,) = world.posts
        payload = assert_push(phone, post, "calendar", f"calendar:ev1:{start}", 3600)
        assert payload["ids"] == {"event": "ev1", "start": str(start)}
        assert payload["g"] == "calendar:ev1"
        # The title, and nothing of the description or the place.
        assert payload["t"] == "Design review" and payload["b"] == ""
        assert "Q3" not in json.dumps(payload) and "Room" not in json.dumps(payload)


# When a calendar push that failed is sent again, in seconds from its first try.
REPEATS = [0, 10, 40, 100, 220, 460]


def in_seconds(seconds):
    return int((time.time() + seconds) * 1_000_000_000)


def tries(world, device, *outcomes):
    """Answers as `answers` does, and returns when each try was made."""
    made, answer = [], answers(*outcomes)

    def respond():
        made.append(round(world.clock))
        return answer()

    world.responses[device.endpoint] = respond
    return made


@pytest.mark.parametrize("failure, err", [
    (503, "server_error"), (OSError("no route"), "network"), (asyncio.TimeoutError(), "timeout"),
])
def test_a_failed_calendar_push_is_sent_again_and_then_given_up(world, fn, failure, err):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    made = tries(world, phone, failure)
    dispatch(fn, **alerted(start=in_seconds(900)))
    assert made == REPEATS
    assert world.status("u1")[phone.sid]["err"] == err

    # One that gets through ends it, and is the same notification to the device.
    world.posts.clear()
    start = in_seconds(900)
    tries(world, phone, failure, failure, 201)
    dispatch(fn, **alerted(start=start))
    assert [phone.open(post)["dk"] for post in world.posts] == [f"calendar:ev1:{start}"] * 3
    assert len({post.headers["Topic"] for post in world.posts}) == 1
    assert world.status("u1")[phone.sid]["err"] is None


@pytest.mark.parametrize("begins, expected", [(105, 4), (100, 3), (65, 3), (15, 3)])
def test_a_calendar_push_is_not_sent_again_once_the_event_has_begun(world, fn, begins, expected):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    made = tries(world, phone, 503)
    dispatch(fn, **alerted(start=in_seconds(begins)))
    assert made == REPEATS[:expected]
    assert world.clock == made[-1]  # Its result isn't kept back until the event begins.


@pytest.mark.parametrize("begins", [0, -5])  # Open WebUI looks for alerts every few seconds.
@pytest.mark.parametrize("failure, expected", [
    (503, [0, 10, 40]),
    (OSError("no route"), [0, 10, 40]),
    (asyncio.TimeoutError(), [0, 10, 40]),
    (429, [0, 1, 3, 7, 15, 23, 31, 39, 47, 55]),
])
def test_a_reminder_at_the_events_start_is_sent_again_for_a_minute(world, fn, begins, failure, expected):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    made = tries(world, phone, failure)
    dispatch(fn, **alerted(start=in_seconds(begins)))
    assert made == expected
    assert world.clock <= 60


def test_a_reminder_at_the_events_start_waits_a_minute_for_its_hosts_name(world, fn):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    world.dns["relay.example"] = []

    async def run():
        await handle(fn, **alerted(start=in_seconds(0)))
        await asyncio.sleep(15)
        del world.dns["relay.example"]
        await fn._wait_idle()

    asyncio.run(run())
    assert len(world.posts) == 1 and world.clock == 40


def test_a_calendar_push_that_uses_up_a_trys_time_is_sent_again(world, fn):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    world.takes[phone.endpoint] = 100
    # A post is recorded as it leaves, and cut off after a minute.
    made = []
    post = Session.post

    def noted(self, *args, **kwargs):
        made.append(round(world.clock))
        return post(self, *args, **kwargs)

    with pytest.MonkeyPatch.context() as patch:
        patch.setattr(Session, "post", noted)
        dispatch(fn, **alerted(start=in_seconds(3600)), admin={"timeout_s": 60})
        assert made == [0, 70, 160, 280, 460, 760]
        assert world.status("u1")[phone.sid]["err"] == "timeout"

        # One that is answered in time ends it.
        made.clear()
        began = round(world.clock)

        async def run():
            fn.valves = fn.Valves(timeout_s=60)
            await handle(fn, **alerted(start=in_seconds(3600)))
            await posts(world, 7)
            world.takes.clear()
            await fn._wait_idle()

        asyncio.run(run())
    assert [at - began for at in made] == [0, 70]
    assert world.status("u1")[phone.sid]["err"] is None


def test_a_repeated_calendar_push_is_cut_off_as_the_event_begins(world, fn):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)

    def slow_from_now_on():
        world.takes[phone.endpoint] = 60
        return 503

    world.responses[phone.endpoint] = slow_from_now_on
    dispatch(fn, **alerted(start=in_seconds(75)), admin={"timeout_s": 30})
    # At 0, at 10 for 30 seconds, and at 70.
    assert len(world.posts) == 3 and 74 < world.clock <= 75
    assert world.status("u1")[phone.sid]["err"] == "timeout"


@pytest.mark.parametrize("answer", [201, 400, 413, 410])
def test_a_calendar_push_that_was_answered_for_good_is_not_sent_again(world, fn, answer):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    made = tries(world, phone, answer)
    dispatch(fn, **alerted(start=in_seconds(900)))
    assert made == [0]


def test_only_calendar_pushes_are_sent_again_after_a_failure(world, fn):
    phone = Device(origin="any")
    automation_world(world, phone, events=("reply", "cron"))
    world.responses[phone.endpoint] = 503
    dispatch(fn, **finished())
    dispatch(fn, **ran())
    assert len(world.posts) == 2 and world.clock == 0


@pytest.mark.parametrize("resolves_after, sent_at, address, public", [
    (5, 10, "93.184.216.34", True), (15, 40, "93.184.216.34", True), (5, 10, "10.0.0.5", False),
])
def test_a_calendar_push_is_sent_again_once_the_endpoints_name_resolves(
    world, fn, resolves_after, sent_at, address, public
):
    # What a server that lost its network sees first.
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    world.dns["relay.example"] = []

    async def run():
        await handle(fn, **alerted(start=in_seconds(900)))
        await asyncio.sleep(resolves_after)
        assert world.posts == []
        world.dns["relay.example"] = [address]
        await fn._wait_idle()

    asyncio.run(run())
    assert len(world.posts) == (1 if public else 0)
    if public:
        assert world.clock == sent_at
    else:
        assert world.status("u1")[phone.sid]["err"] == "blocked"


def test_a_calendar_push_waiting_to_be_sent_again_holds_nothing_up(world, fn):
    phone, tablet = Device(origin="any"), Device(events=["calendar"])
    phone.entry["events"] = ["calendar", "reply"]
    world.subscribe("u1", phone, tablet)
    tries(world, phone, 503, 429, 201)

    async def run():
        await handle(fn, **alerted(start=in_seconds(900)))
        await posts(world, 2)
        await asyncio.sleep(1)
        # The other device's result is there; this one's isn't yet.
        assert list(world.status("u1")) == [tablet.sid]
        await handle(fn, **finished())  # Refused once, and in line for its second try.
        await posts(world, 4)
        assert world.clock < 5
        await fn._wait_idle()

    asyncio.run(run())
    assert [phone.open(post)["k"] for post in world.posts_to(phone)] == ["calendar", "reply", "reply", "calendar"]


def test_a_rate_limited_repeat_is_not_sent_again_once_the_event_has_begun(world, fn):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    made = tries(world, phone, 503, 503, 429)
    dispatch(fn, **alerted(start=in_seconds(65)))
    assert made == [0, 10, 40, 41, 43, 47, 55, 63]
    assert world.status("u1")[phone.sid]["err"] == "rate_limited"


def test_a_calendar_push_whose_host_does_not_resolve_ends_with_its_device(world, fn):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    world.dns["relay.example"] = []

    async def run():
        await handle(fn, **alerted(start=in_seconds(900)))
        await asyncio.sleep(5)
        world.subscribe("u1")
        await fn._wait_idle()

    asyncio.run(run())
    assert world.clock == 10 and world.posts == []
    assert world.status("u1") == {}


def test_a_repeated_calendar_push_that_is_rate_limited_is_given_up_after_a_minute(world, fn):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)
    made = tries(world, phone, 503, 429)
    dispatch(fn, **alerted(start=in_seconds(900)))
    assert made[1] == 10 and 10 < made[-1] <= 70
    assert world.status("u1")[phone.sid]["err"] == "rate_limited"


def test_a_calendar_push_being_sent_again_counts_as_one_until_it_ends(world, fn, plugin, monkeypatch):
    monkeypatch.setattr(plugin, "MAX_SENDING_AGAIN", 1)
    first, second, third = (Device(events=["calendar"]) for _ in range(3))
    for user, device in (("u1", first), ("u2", second), ("u3", third)):
        world.subscribe(user, device)
        tries(world, device, 503, 201)

    async def run():
        fn.valves = fn.Valves(timeout_s=30)
        await handle(fn, **alerted(start=in_seconds(900)))
        await posts(world, 1)
        await asyncio.sleep(1)
        world.takes[first.endpoint] = 20
        await asyncio.sleep(14)  # Its second try is out, from 10 to 30 seconds.
        await handle(fn, **alerted(owner="u2", start=in_seconds(900)))
        await fn._wait_idle()
        # Once it has ended there is room again.
        await handle(fn, **alerted(owner="u3", start=in_seconds(900)))
        await fn._wait_idle()

    asyncio.run(run())
    assert [len(world.posts_to(device)) for device in (first, second, third)] == [2, 1, 2]


def test_calendar_pushes_to_send_again_leave_room_for_others(world, fn, plugin, monkeypatch):
    monkeypatch.setattr(plugin, "MAX_PENDING_JOBS", 4)
    monkeypatch.setattr(plugin, "MAX_SENDING_AGAIN", 2)
    phone = Device(origin="any")
    phone.entry["events"] = ["calendar", "reply"]
    world.subscribe("u1", phone)
    made = tries(world, phone, 503)

    async def run():
        for i in range(4):
            event = alerted(start=in_seconds(900 + i))
            await handle(fn, **event)
        await posts(world, 4)
        await asyncio.sleep(1)
        assert len(fn._tasks) == 2
        await handle(fn, **finished())
        await posts(world, 5)
        await fn._wait_idle()

    asyncio.run(run())
    assert made.count(0) == 4 and made.count(10) == 2


def test_an_archived_account_gets_no_reply_task_or_calendar_push(world, fn):
    # Open WebUI 0.14.1 archives an account without ending a reply it was
    # running; its subscriptions stay stored.
    phone = Device()
    automation_world(world, phone, events=("reply", "cron", "calendar"))
    world.archived.add("u1")
    dispatch(fn, **finished(req=request("Conduit/2.4.1 (iOS)")))
    dispatch(fn, **ran())
    dispatch(fn, **alerted())
    assert world.posts == []

    world.archived.discard("u1")
    dispatch(fn, **alerted())
    assert len(world.posts) == 1


def test_an_account_archived_while_its_push_waits_to_send_gets_none(world, fn):
    # Sends wait their turn (16 at a time, each up to timeout_s), so the
    # account is read again when its first send gets one.
    phone = Device()
    automation_world(world, phone, events=("reply",))
    world.after_user_read = lambda: world.archived.add("u1")
    dispatch(fn, **finished(req=request("Conduit/2.4.1 (iOS)")))
    assert world.posts == []
    assert world.writes == []

    # In a channel: one archived after the bulk read is left out; another
    # still gets it.
    world.archived.clear()
    devices = channel_world(world)
    world.after_user_read = lambda: world.archived.add("c")
    dispatch(fn, **posted(world))
    assert [post.url for post in world.posts] == [devices["b"].endpoint]

    # An account that cannot be read again gets nothing.
    world.posts.clear()
    world.archived.clear()
    world.after_user_read = None
    world.fail.update({"get_user", "get_users"})
    dispatch(fn, **posted(world))
    assert world.posts == []


def test_a_calendar_alert_needs_its_event_start_and_owner(world, fn):
    phone = Device()
    phone.entry["events"] = ["calendar"]
    world.subscribe("u1", phone)
    for broken in ({"event_id": ""}, {"start_at": None}, {"start_at": "soon"}, {"user_id": ""}):
        event = alerted()
        event["data"].update(broken)
        dispatch(fn, **event)
    assert world.posts == []


# Channels


def channel_world(world, kind="group", name="design", members=("a", "b", "c"), muted=(), access=None):
    world.names.update({"a": "Alice", "b": "Bob", "c": "Carol", "d": "Dan"})
    world.channels["ch1"] = {"id": "ch1", "type": kind, "name": name, "deleted_at": None, "archived_at": None}
    world.members["ch1"] = [{"user_id": uid, "is_channel_muted": uid in muted} for uid in members]
    if access is not None:
        world.access["ch1"] = set(access)
    world.messages["msg1"] = {
        "id": "msg1", "channel_id": "ch1", "user_id": "a", "parent_id": None,
        "content": "Hi <@U:b|Bob>, see **this**", "user": {"id": "a", "name": "Alice"},
    }
    devices = {}
    for uid in ("a", "b", "c", "d"):
        devices[uid] = Device()
        world.subscribe(uid, devices[uid])
    return devices


def posted(world, actor_name="Alice", actor_id="a", actor_type="user", message="msg1"):
    data = {"channel_id": "ch1", "content_preview": "Hi"}
    return dict(name="message.created", data=data, actor={"id": actor_id, "name": actor_name, "type": actor_type},
                subject={"type": "message", "id": message})


def test_group_channel_message_reaches_other_members(world, fn):
    devices = channel_world(world, muted=("c",), members=("a", "b", "c", "d"))
    dispatch(fn, **posted(world))
    assert sorted(post.url for post in world.posts) == sorted([devices["b"].endpoint, devices["d"].endpoint])
    payload = assert_push(devices["b"], world.posts_to(devices["b"])[0], "channel", "channel:ch1:msg1", 86400)
    assert payload["ids"] == {"channel": "ch1", "msg": "msg1"}
    assert payload["t"] == "#design"
    assert payload["a"] == "Alice"
    assert payload["b"] == "Hi @Bob, see this"
    assert payload["g"] == "channel:ch1"


def test_an_archived_member_hears_of_nothing(world, fn):
    # Open WebUI 0.14.1 keeps an archived account's memberships and stored
    # valves; it cannot sign in, so its devices hear of nothing.
    devices = channel_world(world, members=("a", "b", "c", "d"))
    world.archived.add("b")
    dispatch(fn, **posted(world))
    assert sorted(post.url for post in world.posts) == sorted([devices["c"].endpoint, devices["d"].endpoint])


def test_muted_members_hear_of_messages_that_mention_them(world, fn):
    # The message mentions Bob; muting a channel leaves only mentions.
    devices = channel_world(world, muted=("b", "c"), members=("a", "b", "c", "d"))
    dispatch(fn, **posted(world))
    assert sorted(post.url for post in world.posts) == sorted([devices["b"].endpoint, devices["d"].endpoint])


def test_a_long_message_of_unclosed_mentions_is_scanned_quickly(world, fn):
    devices = channel_world(world, muted=("b",), members=("a", "b"))
    world.messages["msg1"]["content"] = "<@U:" * 200_000 + "x <@U:b|Bob>"
    started = time.monotonic()
    dispatch(fn, **posted(world))
    assert time.monotonic() - started < 0.5
    assert [post.url for post in world.posts] == [devices["b"].endpoint]


def test_standard_channel_requires_read_access_and_membership(world, fn):
    devices = channel_world(world, kind=None, access=("a", "b", "d"))
    dispatch(fn, **posted(world))
    # c is a member without access; d has access but never joined.
    assert [post.url for post in world.posts] == [devices["b"].endpoint]


def test_dm_title_is_the_sender(world, fn):
    devices = channel_world(world, kind="dm", name="", members=("a", "b"))
    dispatch(fn, **posted(world))
    (post,) = world.posts
    payload = devices["b"].open(post)
    assert payload["t"] == "Alice" and payload["a"] == "Alice"


def thread_reply(world, parent_author="c", reply_to=None, content="Agreed"):
    """msg1 becomes Alice's reply in the thread under Carol's (or another's) message."""
    world.messages["root"] = {
        "id": "root", "channel_id": "ch1", "user_id": parent_author, "parent_id": None,
        "content": "Plan the picnic", "user": {"id": parent_author, "name": world.names[parent_author]},
    }
    world.messages["msg1"].update(parent_id="root", reply_to_id=reply_to, content=content)


def test_a_thread_reply_reaches_the_author_it_replies_under_and_those_it_mentions(world, fn):
    devices = channel_world(world, members=("a", "b", "c", "d"))
    thread_reply(world, content="Count me in, <@U:b|Bob>")
    dispatch(fn, **posted(world))
    # Carol wrote the message the thread is under; Bob is mentioned; Dan is neither.
    assert sorted(post.url for post in world.posts) == sorted([devices["b"].endpoint, devices["c"].endpoint])
    payload = assert_push(devices["c"], world.posts_to(devices["c"])[0], "channel", "channel:ch1:msg1", 86400)
    # The thread it is in, so a tap opens it there.
    assert payload["ids"] == {"channel": "ch1", "msg": "msg1", "thread": "root"}
    assert payload["t"] == "#design" and payload["a"] == "Alice"
    assert payload["b"] == "Count me in, @Bob"


def test_a_thread_reply_that_quotes_a_message_reaches_its_author_instead(world, fn):
    # As in Open WebUI: the message replied to, when there is one, else the thread's.
    devices = channel_world(world, members=("a", "b", "c", "d"))
    world.messages["quoted"] = {
        "id": "quoted", "channel_id": "ch1", "user_id": "d", "parent_id": "root", "content": "Sandwiches?",
        "user": {"id": "d", "name": "Dan"},
    }
    thread_reply(world, reply_to="quoted")
    dispatch(fn, **posted(world))
    assert [post.url for post in world.posts] == [devices["d"].endpoint]


def test_a_thread_reply_keeps_the_channel_rules(world, fn):
    # A muted author hears only when mentioned.
    devices = channel_world(world, muted=("b", "c"), members=("a", "b", "c", "d"))
    thread_reply(world, content="Count me in, <@U:b|Bob>")
    dispatch(fn, **posted(world))
    assert [post.url for post in world.posts] == [devices["b"].endpoint]

    # Replying under one's own message tells nobody.
    world.posts.clear()
    devices = channel_world(world, members=("a", "b", "c"))
    thread_reply(world, parent_author="a")
    dispatch(fn, **posted(world))
    assert world.posts == []

    # Standard channels: only members who can still read it.
    devices = channel_world(world, kind=None, members=("a", "b", "c", "d"), access=("a", "b", "d"))
    thread_reply(world, content="Count me in, <@U:b|Bob> and <@U:d|Dan>")
    world.members["ch1"] = [m for m in world.members["ch1"] if m["user_id"] != "d"]
    dispatch(fn, **posted(world))
    # Carol lost access; Dan has access but never joined.
    assert [post.url for post in world.posts] == [devices["b"].endpoint]


def test_a_thread_replys_delivery_keeps_devices_added_or_removed_meanwhile(world, fn):
    # Carol's devices change while the push to her is out: the app adds one,
    # then removes another. Delivery status is written to what is stored then.
    devices = channel_world(world, members=("a", "c"))
    thread_reply(world)
    old, newcomer = Device(), Device()
    world.subscribe("c", devices["c"], old)
    world.responses[old.endpoint] = 201

    def app_subscribes_and_removes():
        world.subscribe("c", devices["c"], newcomer)

    # A channel finds its recipients in one batch read; the commit's first
    # look is the first single read, and the app writes right after it.
    world.after_read[1] = app_subscribes_and_removes
    dispatch(fn, **posted(world))
    assert sorted(post.url for post in world.posts) == sorted([devices["c"].endpoint, old.endpoint])
    assert [entry["sid"] for entry in world.stored("c")] == [devices["c"].sid, newcomer.sid]


def test_a_models_reply_notifies_no_one(world, fn):
    # Alice asks a model while replying in the thread under Bob's message. Open
    # WebUI inserts the model's reply as an empty thread message by Alice,
    # marked with the model, and fills it in later.
    devices = channel_world(world, members=("a", "b", "c"))
    world.names["b"] = "Bob"
    thread_reply(world, parent_author="b", content="")
    world.messages["msg1"]["meta"] = {"model_id": "gpt", "model_name": "GPT"}
    dispatch(fn, **posted(world))
    assert world.posts == []

    # In "channel" response mode the model's reply is a top-level message.
    devices = channel_world(world, members=("a", "b", "c"))
    world.messages["msg1"].update(content="", meta={"model_id": "gpt", "model_name": "GPT"})
    dispatch(fn, **posted(world))
    assert world.posts == []


def test_a_thread_reply_under_another_channels_message_reaches_only_mentions(world, fn):
    devices = channel_world(world, members=("a", "b", "c"))
    thread_reply(world)
    world.messages["root"]["channel_id"] = "elsewhere"
    dispatch(fn, **posted(world))
    assert world.posts == []


def test_chat_messages_do_not_notify(world, fn):
    channel_world(world)
    dispatch(fn, name="message.created", data={"chat_id": "c1", "role": "user", "content_preview": "hi"},
             actor={"id": "a", "type": "user"}, subject={"type": "message", "id": "m1"})
    assert world.posts == [] and world.calls == []


def test_standard_channels_stay_quiet_without_the_access_helper(world, fn, monkeypatch):
    # Membership alone doesn't prove read access, so a member who lost it isn't sent the preview.
    channel_world(world, kind=None, access=("a", "b"))
    monkeypatch.setitem(sys.modules, "open_webui.routers.channels", None)
    dispatch(fn, **posted(world))
    assert world.posts == []
    # Group channels need no access check: their members are their readers.
    devices = channel_world(world, kind="group")
    dispatch(fn, **posted(world))
    assert sorted(post.url for post in world.posts) == sorted([devices["b"].endpoint, devices["c"].endpoint])


def test_access_lookup_failure_sends_nothing(world, fn):
    channel_world(world, kind=None, access=("a", "b"))
    world.fail.add("access")
    dispatch(fn, **posted(world))
    assert world.posts == []


@pytest.mark.parametrize("cap,count", [(1, 1), (0, 0)])
def test_channel_recipients_are_capped(world, fn, cap, count):
    channel_world(world)
    dispatch(fn, admin={"max_channel_recipients": cap}, **posted(world))
    assert len(world.posts) == count


def test_channel_reads_encrypted_valves_and_survives_a_failed_batch_read(world, fn):
    devices = channel_world(world)
    world.encrypted.add("b")
    dispatch(fn, **posted(world))
    assert sorted(post.url for post in world.posts) == sorted([devices["b"].endpoint, devices["c"].endpoint])

    world.posts.clear()
    world.fail.add("get_users")
    dispatch(fn, **posted(world))
    assert sorted(post.url for post in world.posts) == sorted([devices["b"].endpoint, devices["c"].endpoint])

    # The one-by-one read keeps an archived account out too, and an account
    # it cannot read is left out rather than notified.
    world.posts.clear()
    world.archived.add("c")
    dispatch(fn, **posted(world))
    assert [post.url for post in world.posts] == [devices["b"].endpoint]
    world.posts.clear()
    world.fail.add("get_user")
    dispatch(fn, **posted(world))
    assert world.posts == []


MEGABYTE = 1_000_000
FAST_ENOUGH_S = 0.25  # 50 KB of "[" used to take seconds


def _elapsed(fn, *args):
    start = time.perf_counter()
    fn(*args)
    return time.perf_counter() - start


@pytest.mark.parametrize(
    "text",
    ["[" * MEGABYTE, "![" * (MEGABYTE // 2), "<@U:" * (MEGABYTE // 4), "<@U:x|" * (MEGABYTE // 6),
     "<details>" * (MEGABYTE // 9), "<think " * (MEGABYTE // 7), "<$x|" * (MEGABYTE // 4)],
    ids=["brackets", "images", "mentions", "labelled_mentions", "details", "think", "skills"],
)
def test_preview_of_a_huge_message_is_fast(plugin, text):
    assert _elapsed(plugin._preview, text) < FAST_ENOUGH_S
    assert _elapsed(plugin._MENTION.sub, "", text) < FAST_ENOUGH_S
    assert _elapsed(plugin._title, text) < FAST_ENOUGH_S


def test_openings_without_an_end_take_time_by_their_length(plugin):
    # A second or so, a few on a busy machine. Reading on to the end of the text
    # from each opening takes many minutes.
    assert _elapsed(plugin._names, "<$x|" * (MEGABYTE // 4)) < 30


def test_names_are_read_as_the_app_reads_them(plugin):
    cases = json.loads((ROOT / "packages/conduit_core/test/fixtures/question_mentions.json").read_text("utf-8"))
    assert cases
    for case in cases:
        times = case.get("times", 1)
        assert plugin._names(case["sent"] * times) == case["shown"] * times, case["name"]


def test_a_title_made_of_a_first_message_says_the_names_picked_in_it(world, fn):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    marked = "Ask <@M:gpt-4|GPT-4> to <$sk1|Tidy> it"
    dispatch(fn, **finished(title=marked, message="<$sk1|Tidy> did it."))
    payload = phone.open(world.posts_to(phone)[-1])
    assert (payload["t"], payload["b"]) == ("Ask @GPT-4 to $Tidy it", "$Tidy did it.")
    world.titles["c1"] = marked
    dispatch(fn, **failed())
    payload = phone.open(world.posts_to(phone)[-1])
    assert (payload["k"], payload["t"]) == ("reply_failed", "Ask @GPT-4 to $Tidy it")

def test_preview_reads_only_the_start_of_a_long_message(plugin):
    preview = plugin._preview("Hi <@U:b|Bob>, " + "[" * MEGABYTE)
    assert preview.startswith("Hi @Bob, [[[") and preview.endswith("…")
    assert plugin._preview("Look: <think>" + "secret " * 1000) == "Look:…"


def test_huge_channel_message_notifies_with_a_short_preview(world, fn):
    devices = channel_world(world)
    world.messages["msg1"]["content"] = "Hi <@U:b|Bob>, " + "[" * MEGABYTE
    assert _elapsed(lambda: dispatch(fn, **posted(world))) < 1.0
    payload = devices["b"].open(world.posts_to(devices["b"])[0])
    assert payload["b"].startswith("Hi @Bob, [[[") and len(payload["b"]) == 200


def test_webhook_messages_notify_every_member(world, fn):
    devices = channel_world(world)
    dispatch(fn, **posted(world, actor_name="CI bot", actor_id="hook1", actor_type="webhook"))
    assert len(world.posts) == 3
    payload = devices["a"].open(world.posts_to(devices["a"])[0])
    assert payload["a"] == "CI bot" and payload["t"] == "#design"


# Pruning and status


def test_gone_endpoints_are_pruned(world, fn):
    gone, missing, fine = Device(origin="any"), Device(origin="any"), Device(origin="any")
    world.subscribe("u1", gone, missing, fine)
    world.responses[gone.endpoint] = 410
    world.responses[missing.endpoint] = 404
    dispatch(fn, **finished())
    assert len(world.posts) == 3
    assert [entry["sid"] for entry in world.stored("u1")] == [fine.sid]
    status = world.status("u1")
    assert {sid: (s["code"], s["err"]) for sid, s in status.items()} == {
        gone.sid: (410, "gone"), missing.sid: (404, "gone"), fine.sid: (201, None),
    }
    assert len(world.writes) == 1


def test_pruning_keeps_a_device_that_resubscribed_meanwhile(world, fn):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    renewed = dict(phone.entry, endpoint="https://relay.example/v1/push/renewed")

    def resubscribe_then_410():
        world.subscribe("u1", raw=[renewed])
        return 410

    world.responses[phone.endpoint] = resubscribe_then_410
    dispatch(fn, **finished())
    assert world.stored("u1") == [renewed]
    assert world.status("u1")[phone.sid]["code"] == 410


def test_commit_applies_its_change_to_a_fresh_read(world, fn, plugin, monkeypatch):
    gone, fine, newcomer = Device(origin="any"), Device(origin="any"), Device(origin="any")
    world.subscribe("u1", gone, fine)
    world.responses[gone.endpoint] = 410
    parsed_by_commit = []
    parse = plugin._parse_subscription
    monkeypatch.setattr(plugin, "_parse_subscription", lambda raw: parsed_by_commit.append(raw["sid"]) or parse(raw))

    def app_subscribes_a_device():
        stored = world.valves["u1"]
        stored["subscriptions"] = json.dumps(world.stored("u1") + [newcomer.entry])

    # Read 1 finds the targets; read 2 is the commit's first look, and the app
    # writes right after it. The commit's write reads under the lock.
    world.after_read[2] = app_subscribes_a_device
    dispatch(fn, **finished())
    assert [entry["sid"] for entry in world.stored("u1")] == [fine.sid, newcomer.sid]
    assert {sid: s["err"] for sid, s in world.status("u1").items()} == {gone.sid: "gone", fine.sid: None}
    assert world.calls.count("get_user_valves") == 2 and len(world.writes) == 1
    # The locked read only parses what changed since the first look.
    assert parsed_by_commit == [gone.sid, fine.sid, newcomer.sid]

    # Nothing to change: one look, no locked read and no write.
    delivered = {"code": 201, "at": int(time.time()), "err": None}
    world.subscribe("u1", fine, newcomer, status={fine.sid: delivered, newcomer.sid: delivered})
    world.calls.clear()
    writes = len(world.writes)
    dispatch(fn, **finished(msg="m2"))
    assert world.calls.count("get_user_valves") == 2 and len(world.writes) == writes


# Open WebUI's database for real: its user table on a SQLite file, through
# SQLAlchemy and aiosqlite at the versions Open WebUI pins, with its read and
# write of user valves as Open WebUI's own code does them.


def _sealed(valves):
    return "enc:" + json.dumps(valves)


def _opened(value):
    if isinstance(value, dict):
        return value
    return json.loads(value[4:]) if isinstance(value, str) and value.startswith("enc:") else {}


class Store:
    def __init__(self, path, journal, busy_ms=5000):
        from sqlalchemy import JSON, Column, String, event
        from sqlalchemy.ext.asyncio import AsyncSession, async_sessionmaker, create_async_engine
        from sqlalchemy.orm import declarative_base
        from sqlalchemy.pool import NullPool

        self.path = str(path)
        with closing(sqlite3.connect(self.path)) as conn:
            conn.execute('CREATE TABLE "user" (id VARCHAR PRIMARY KEY, settings JSON)')
            conn.commit()
        # Each dispatch runs its own event loop: no connection outlives one.
        self.engine = create_async_engine("sqlite+aiosqlite:///" + self.path, poolclass=NullPool)

        @event.listens_for(self.engine.sync_engine, "connect")
        def pragmas(connection, _record):
            cursor = connection.cursor()
            cursor.execute("PRAGMA journal_mode=" + journal)
            cursor.execute("PRAGMA busy_timeout=%d" % busy_ms)
            cursor.close()

        class User(declarative_base()):
            __tablename__ = "user"
            id = Column(String, primary_key=True)
            settings = Column(JSON, nullable=True)

        self.User = User
        self.sessions = async_sessionmaker(bind=self.engine, class_=AsyncSession, autocommit=False, autoflush=False)

    def install(self, monkeypatch):
        """Open WebUI's session, user model, valve encryption and user-valve methods, on this file."""
        from sqlalchemy import select

        store = self

        @asynccontextmanager
        async def get_async_db_context(db=None):
            async with store.sessions() as session:
                yield session

        class Functions:
            # As open_webui/models/functions.py at the pin: the read in one
            # session, then the user read and written back whole in others.
            async def get_user_valves_by_id_and_user_id(self, id, user_id, db=None):
                async with get_async_db_context() as session:
                    result = await session.execute(select(store.User.settings).filter_by(id=user_id))
                    settings = result.scalar_one_or_none() or {}
                return _opened(settings.get("functions", {}).get("valves", {}).get(id))

            async def update_user_valves_by_id_and_user_id(self, id, user_id, valves, db=None):
                async with get_async_db_context() as session:
                    user = await session.get(store.User, user_id)
                    settings = copy.deepcopy(user.settings or {})
                settings.setdefault("functions", {}).setdefault("valves", {})[id] = _sealed(valves)
                async with get_async_db_context() as session:
                    user = await session.get(store.User, user_id)
                    user.settings = settings
                    await session.commit()
                return valves

        async def get_users_by_user_ids(user_ids, db=None):
            async with get_async_db_context() as session:
                rows = await session.execute(select(store.User).filter(store.User.id.in_(user_ids)))
                return [SimpleNamespace(id=u.id, settings=u.settings, archived_at=None) for u in rows.scalars()]

        for name in ("open_webui.internal",):
            monkeypatch.setitem(sys.modules, name, types.ModuleType(name))
        monkeypatch.setitem(
            sys.modules, "open_webui.internal.db",
            types.SimpleNamespace(get_async_db_context=get_async_db_context, __name__="open_webui.internal.db"),
        )
        monkeypatch.setattr(sys.modules["open_webui.models.users"], "User", self.User, raising=False)
        monkeypatch.setattr(sys.modules["open_webui.models.users"].Users, "get_users_by_user_ids", get_users_by_user_ids)
        monkeypatch.setattr(sys.modules["open_webui.models.functions"], "Functions", Functions())
        monkeypatch.setattr(sys.modules["open_webui.utils.valves"], "decrypt_valves", _opened)
        monkeypatch.setattr(sys.modules["open_webui.utils.valves"], "encrypt_valves", _sealed, raising=False)

    def settings(self, user_id):
        with closing(sqlite3.connect(self.path)) as conn:
            row = conn.execute('SELECT settings FROM "user" WHERE id = ?', (user_id,)).fetchone()
        return json.loads(row[0]) if row and row[0] else None

    def put(self, user_id, settings):
        with closing(sqlite3.connect(self.path)) as conn:
            conn.execute('INSERT OR REPLACE INTO "user" (id, settings) VALUES (?, ?)', (user_id, json.dumps(settings)))
            conn.commit()

    def valves(self, user_id):
        return _opened(self.settings(user_id)["functions"]["valves"][FID])

    def stored(self, user_id):
        return json.loads(self.valves(user_id)["subscriptions"])

    def app_saves(self, user_id, entries, read):
        """The app saving the valves over REST, as Open WebUI writes them: the
        whole settings it read, with this function's valves replaced. Waits
        for no lock: a held one raises at once."""
        settings = copy.deepcopy(read)
        valves = _opened(settings["functions"]["valves"][FID])
        valves["subscriptions"] = json.dumps(entries)
        settings["functions"]["valves"][FID] = _sealed(valves)
        with closing(sqlite3.connect(self.path, timeout=0, isolation_level=None)) as conn:
            conn.execute('UPDATE "user" SET settings = ? WHERE id = ?', (json.dumps(settings), user_id))


@pytest.fixture(params=["delete", "wal"])
def store(request, world, monkeypatch, tmp_path):
    store = Store(tmp_path / "webui.db", request.param)
    store.install(monkeypatch)
    return store


def test_a_save_landing_while_the_function_writes_is_never_undone(store, monkeypatch):
    plugin = load_function(monkeypatch)
    fn = plugin.Event()
    leaving, staying, joining = Device(origin="any"), Device(origin="any"), Device(origin="any")
    others = {"ui": {"theme": "dark"}, "functions": {"valves": {"weather": _sealed({"city": "Oslo"})}}}
    store.put("u1", copy.deepcopy(others))
    settings = store.settings("u1")
    settings["functions"]["valves"][FID] = _sealed(
        {"subscriptions": json.dumps([leaving.entry, staying.entry]), "status": "{}"}
    )
    store.put("u1", settings)

    merge, looks, read, refused = plugin._merge_commit, [], {}, []

    def merge_then_app_saves(stored, *args):
        changed = merge(stored, *args)
        looks.append(changed)
        if len(looks) == 2:
            # The function has read what it writes back. The app saves now:
            # one device unsubscribes and another subscribes.
            read.update(store.settings("u1"))
            try:
                store.app_saves("u1", [staying.entry, joining.entry], read)
            except sqlite3.OperationalError as error:
                refused.append(str(error))
        return changed

    monkeypatch.setattr(plugin, "_merge_commit", merge_then_app_saves)
    dispatch(fn, **finished())
    # Held off by the function's lock, the save goes in once it is let go,
    # as Open WebUI's would after waiting, from what it read before.
    if refused:
        store.app_saves("u1", [staying.entry, joining.entry], read)

    assert looks == [True, True]
    assert [entry["sid"] for entry in store.stored("u1")] == [staying.sid, joining.sid]
    assert refused == ["database is locked"]
    settings = store.settings("u1")
    assert settings["ui"] == others["ui"]
    assert settings["functions"]["valves"]["weather"] == others["functions"]["valves"]["weather"]


def test_the_locked_write_changes_only_this_functions_valves(store, world, monkeypatch):
    plugin = load_function(monkeypatch)
    fn = plugin.Event()
    gone, phone = Device(origin="any"), Device(origin="any")
    store.put("u1", {
        "ui": {"theme": "dark", "chatBubble": True},
        "functions": {"valves": {
            "weather": _sealed({"city": "Oslo"}),
            FID: _sealed({"subscriptions": json.dumps([gone.entry, phone.entry]), "status": "{}"}),
        }},
    })
    before = store.settings("u1")
    world.responses[gone.endpoint] = 410
    dispatch(fn, **finished())

    after = store.settings("u1")
    assert after["ui"] == before["ui"]
    assert after["functions"]["valves"]["weather"] == before["functions"]["valves"]["weather"]
    assert after["functions"]["valves"][FID].startswith("enc:")
    assert [entry["sid"] for entry in store.stored("u1")] == [phone.sid]
    status = json.loads(store.valves("u1")["status"])
    assert {sid: entry["err"] for sid, entry in status.items()} == {gone.sid: "gone", phone.sid: None}


def test_without_the_locked_write_nothing_is_written_and_it_says_so_once(world, monkeypatch, caplog):
    # This harness offers no open_webui.internal.db: as a future Open WebUI
    # that moved it would.
    plugin = load_function(monkeypatch)
    fn = plugin.Event()
    gone, phone = Device(origin="any"), Device(origin="any")
    world.subscribe("u1", gone, phone)
    world.responses[gone.endpoint] = 410
    caplog.set_level(logging.WARNING)
    dispatch(fn, **finished())
    dispatch(fn, **finished(msg="m2"))

    assert world.writes == []
    assert [entry["sid"] for entry in world.stored("u1")] == [gone.sid, phone.sid]
    warnings = [record.getMessage() for record in caplog.records if record.levelno >= logging.WARNING]
    assert warnings == [
        "conduit push: delivery status is not being saved: this Open WebUI did not "
        "allow the locked write of user valves (ModuleNotFoundError)"
    ]
    for secret in (gone.sid, phone.sid, gone.endpoint, phone.endpoint, "u1", "c1", "Trip ideas"):
        assert secret not in caplog.text


def test_a_failed_status_write_says_so_by_kind_until_one_succeeds(world, monkeypatch, tmp_path, caplog):
    # A database that answers "locked" at once: no wait in this test.
    store = Store(tmp_path / "webui.db", "delete", busy_ms=0)
    store.install(monkeypatch)
    plugin = load_function(monkeypatch)
    fn = plugin.Event()
    phone = Device(origin="any")
    store.put("u1", {"functions": {"valves": {FID: _sealed({"subscriptions": json.dumps([phone.entry])})}}})
    caplog.set_level(logging.WARNING)

    def warnings():
        return [record.getMessage() for record in caplog.records if record.levelno >= logging.WARNING]

    def deliver_while_locked(msg):
        # Another writer holds the database: the lock can't be taken.
        with closing(sqlite3.connect(store.path, isolation_level=None)) as holder:
            holder.execute("BEGIN IMMEDIATE")
            dispatch(fn, **finished(msg=msg))
            holder.execute("ROLLBACK")

    failed = "conduit push: a delivery status write failed, and nothing was written (%s)"
    deliver_while_locked("m1")
    assert warnings() == [failed % "OperationalError"]
    # The same kind again: said once.
    deliver_while_locked("m2")
    assert len(warnings()) == 1
    # Another kind is still said.
    locked = plugin._update_user_valves_locked

    async def outage(*args):
        raise ConnectionRefusedError("refused")

    monkeypatch.setattr(plugin, "_update_user_valves_locked", outage)
    dispatch(fn, **finished(msg="m3"))
    assert warnings()[1:] == [failed % "ConnectionRefusedError"]
    assert "status" not in store.valves("u1")

    # A write that succeeds re-arms them.
    monkeypatch.setattr(plugin, "_update_user_valves_locked", locked)
    dispatch(fn, **finished(msg="m4"))
    assert phone.sid in json.loads(store.valves("u1")["status"])
    store.put("u1", {"functions": {"valves": {FID: _sealed({"subscriptions": json.dumps([phone.entry])})}}})
    deliver_while_locked("m5")
    assert warnings()[2:] == [failed % "OperationalError"]
    for secret in (phone.sid, phone.endpoint, "u1", "c1", "Trip ideas", str(tmp_path)):
        assert secret not in caplog.text


def test_status_is_written_only_when_it_changes(world, fn):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    dispatch(fn, **finished())
    dispatch(fn, **finished(msg="m2"))
    assert len(world.writes) == 1
    world.responses[phone.endpoint] = 429
    dispatch(fn, **finished(msg="m3"))
    assert world.status("u1")[phone.sid]["err"] == "rate_limited"
    world.responses[phone.endpoint] = 201
    dispatch(fn, **finished(msg="m4"))
    assert world.status("u1")[phone.sid] == {"code": 201, "at": pytest.approx(time.time(), abs=60), "err": None}
    assert len(world.writes) == 3


# Subscribing (valves updates)


def test_valves_update_normalizes_subscriptions(world, fn):
    now = int(time.time())
    newer, older = Device(did="same", seen=now - 10), Device(did="same", seen=now - 100)
    stale = Device(seen=now - 31 * DAY)
    future = Device(proto=2)
    oldest_over_cap = Device(seen=now - 50)
    bad_key = Device()
    bad_key.entry["p256dh"] = wp.b64u_encode(os.urandom(64))
    off_curve = Device()
    off_curve.entry["p256dh"] = wp.b64u_encode(b"\x04" + b"\x01" * 64)
    bad_auth = Device()
    bad_auth.entry["auth"] = wp.b64u_encode(os.urandom(15))
    plain_http = Device()
    plain_http.entry["endpoint"] = plain_http.endpoint.replace("https://", "http://")
    bad_sid = Device(sid="not-a-sid")
    keepers = [newer, Device(seen=now - 20)]
    raw = [e.entry for e in (older, newer, stale, future, oldest_over_cap, bad_key, off_curve, bad_auth,
                             plain_http, bad_sid, keepers[1])] + ["junk", {"sid": 3}]
    world.subscribe("u1", raw=raw)

    dispatch(fn, admin={"max_subscriptions_per_user": 2}, **valves_updated())

    assert world.posts == []
    assert [e["sid"] for e in world.stored("u1")] == [newer.sid, future.sid, keepers[1].sid]
    status = world.status("u1")
    assert {sid for sid, s in status.items() if s["err"] == "invalid"} == {
        bad_key.sid, off_curve.sid, bad_auth.sid, plain_http.sid,
    }
    assert len(world.writes) == 1
    # The next pass drops status for entries that are gone; after that nothing changes.
    dispatch(fn, admin={"max_subscriptions_per_user": 2}, **valves_updated())
    assert world.status("u1") == {} and len(world.writes) == 2
    dispatch(fn, admin={"max_subscriptions_per_user": 2}, **valves_updated())
    assert len(world.writes) == 2


def test_non_finite_timestamps_cannot_stop_delivery(world, fn):
    # json.loads reads NaN and Infinity, and a user can store either in their own valves.
    good = Device(origin="any")
    nan_seen = Device(origin="any", seen=float("nan"))
    inf_test = Device(origin="any", test={"nonce": "nonce-0001", "at": float("inf")})
    world.subscribe("u1", nan_seen, inf_test, good)
    dispatch(fn, **finished())
    assert sorted(post.url for post in world.posts) == sorted([inf_test.endpoint, good.endpoint])
    # An entry that can't say when it was last seen expires.
    assert [entry["sid"] for entry in world.stored("u1")] == [inf_test.sid, good.sid]


def test_one_members_broken_valves_cannot_stop_a_channel_fan_out(world, fn):
    devices = channel_world(world)
    world.subscribe("c", Device(seen=float("nan")), Device(seen=float("inf")))
    dispatch(fn, **posted(world))
    assert [post.url for post in world.posts] == [devices["b"].endpoint]


def test_a_future_entry_with_odd_fields_cannot_stop_a_commit(world, fn):
    # Entries for a newer protocol are kept unread, so their sid and endpoint can be anything.
    future = Device(proto=2, sid=["not", "a", "string"], endpoint={"url": "https://x.y"})
    dead, alive = Device(origin="any"), Device(origin="any")
    world.subscribe("u1", future, dead, alive)
    world.responses[dead.endpoint] = 410
    dispatch(fn, **finished())
    assert world.stored("u1") == [future.entry, alive.entry]
    assert world.status("u1")[alive.sid]["code"] == 201


def test_devices_unseen_for_30_days_expire(world, fn):
    now = int(time.time())
    recent, forgotten = Device(origin="any", seen=now - 29 * DAY), Device(origin="any", seen=now - 31 * DAY)
    world.subscribe("u1", recent, forgotten)
    dispatch(fn, **finished())
    assert [post.url for post in world.posts] == [recent.endpoint]
    assert [entry["sid"] for entry in world.stored("u1")] == [recent.sid]


def test_test_push_is_sent_once_per_nonce(world, fn, plugin):
    now = int(time.time())
    phone = Device(test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)
    dispatch(fn, **valves_updated())

    (post,) = world.posts
    assert post.headers["TTL"] == "300"
    payload = assert_push(phone, post, "test", "test:nonce-0001", 300)
    assert payload["n"] == "nonce-0001" and "g" not in payload and payload["ids"] == {}
    assert world.status("u1")[phone.sid] == {
        "code": 201, "at": pytest.approx(now, abs=60), "err": None, "nonce": "nonce-0001", "test": True,
    }

    dispatch(fn, **valves_updated())
    dispatch(plugin.Event(), **valves_updated())  # Another worker sees the stored status.
    world.valves["u1"]["status"] = "{}"  # Conduit rewrote the valves without status.
    dispatch(fn, **valves_updated())
    assert len(world.posts) == 1

    phone.entry["test"] = {"nonce": "nonce-0002", "at": now}
    world.subscribe("u1", phone, status=world.status("u1"))
    dispatch(fn, **valves_updated())
    assert len(world.posts) == 2 and phone.open(world.posts[1])["n"] == "nonce-0002"

    phone.entry["test"] = {"nonce": "nonce-0003", "at": now - 2 * 3600}
    world.subscribe("u1", phone, status=world.status("u1"))
    dispatch(fn, **valves_updated())
    assert len(world.posts) == 2


def test_a_test_push_held_back_by_an_unread_account_is_tried_again(world, fn):
    # The account is read again as the test leaves; a failed read sends and
    # records nothing, and the same nonce goes out on the next save.
    now = int(time.time())
    phone = Device(test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)
    world.fail.update({"get_user", "get_users"})
    dispatch(fn, **valves_updated())
    assert world.posts == [] and world.writes == []

    world.fail.clear()
    dispatch(fn, **valves_updated())
    (post,) = world.posts
    assert phone.open(post)["n"] == "nonce-0001"
    assert world.status("u1")[phone.sid]["nonce"] == "nonce-0001"


def test_test_push_ignores_events_and_origin(world, fn):
    quiet = Device(events=[], test={"nonce": "nonce-quiet", "at": int(time.time())})
    world.subscribe("u1", quiet)
    dispatch(fn, **valves_updated())
    assert quiet.open(world.posts[0])["k"] == "test"


@pytest.mark.parametrize("kw", [{"fid": "someone_else"}, {"scope": None}, {"scope": "admin"}])
def test_other_valves_updates_are_ignored(world, fn, kw):
    world.subscribe("u1", Device(test={"nonce": "nonce-0001", "at": int(time.time())}))
    dispatch(fn, **valves_updated(**kw))
    assert world.posts == [] and world.calls == []


# SSRF


def test_private_endpoints_are_blocked_and_reported(world, fn):
    inside, outside = Device(host="10.0.0.5", origin="any"), Device(origin="any")
    world.blocked_hosts.add("10.0.0.5")
    world.subscribe("u1", inside, outside)
    dispatch(fn, **finished())
    dispatch(fn, **finished(msg="m2"))
    assert [post.url for post in world.posts] == [outside.endpoint] * 2
    assert world.status("u1")[inside.sid]["err"] == "blocked"
    assert world.validated.count(inside.endpoint) == 1  # Cached between events.

    world.validated.clear()
    dispatch(fn, **valves_updated())
    assert world.status("u1")[inside.sid]["err"] == "blocked"


def test_admin_can_allow_private_endpoints(world, fn):
    lan, relay = Device(host="ntfy.lan", origin="any"), Device(origin="any")
    world.blocked_hosts.add("ntfy.lan")
    world.subscribe("u1", lan, relay)

    dispatch(fn, admin={"extra_allowed_hosts": "ntfy.lan, other.lan"}, **finished())
    by_url = {post.url: post for post in world.posts}
    assert by_url[lan.endpoint].safe is False and by_url[relay.endpoint].safe is True
    assert lan.endpoint not in world.validated

    world.posts.clear()
    world.validated.clear()
    dispatch(fn, admin={"allow_private_endpoints": True}, **finished(msg="m2"))
    assert len(world.posts) == 2 and not any(post.safe for post in world.posts)
    assert world.validated == []


def test_private_endpoints_stay_blocked_when_open_webui_allows_local_fetch(world, fn, plugin):
    # With ENABLE_LOCAL_WEB_FETCH on, Open WebUI's validate_url passes private hosts.
    world.dns.update({
        "intranet.example": ["10.1.2.3"], "mixed.example": ["93.184.216.34", "192.168.0.7"],
        "mapped.example": ["::ffff:10.0.0.1"], "nat64.example": ["64:ff9b::a00:1"], "nowhere.example": [],
    })
    inside = [Device(host=host, origin="any") for host in (
        "10.0.0.5", "127.1", "[::1]", "intranet.example", "mixed.example", "mapped.example", "nat64.example",
        "nowhere.example")]
    relay, rebound = Device(origin="any"), Device(origin="any")
    world.subscribe("u1", relay, rebound, *inside)
    # The address check at connect time refuses a host that now resolves inside.
    world.responses[rebound.endpoint] = plugin._BlockedAddress("not a public address")
    dispatch(fn, **finished())
    assert sorted(post.url for post in world.posts) == sorted([relay.endpoint, rebound.endpoint])
    assert all(post.safe for post in world.posts)
    status = world.status("u1")
    assert status[relay.sid]["err"] is None
    assert {device.sid for device in inside + [rebound]} == {sid for sid, s in status.items() if s["err"] == "blocked"}

    world.posts.clear()
    dispatch(fn, admin={"extra_allowed_hosts": "intranet.example"}, **finished(msg="m2"))
    by_url = {post.url: post for post in world.posts}
    assert by_url[inside[3].endpoint].safe is False and by_url[relay.endpoint].safe is True


@pytest.mark.parametrize("address,public", [
    ("93.184.216.34", True), ("2606:2800:220:1::", True), ("64:ff9b::5db8:d822", True),
    ("10.0.0.1", False), ("127.0.0.1", False), ("169.254.169.254", False), ("100.64.0.1", False),
    ("0.0.0.0", False), ("::1", False), ("fe80::1%en0", False), ("fc00::1", False),
    ("::ffff:10.0.0.1", False), ("::a00:1", False), ("2002:a00:1::", False), ("64:ff9b::a00:1", False),
    ("64:ff9b:1:a00:0:100::", False), ("2001:0:4136:e378:8000:63bf:f5ff:fffe", False), ("nonsense", False),
])
def test_public_address_rule(plugin, address, public):
    assert plugin._is_public_address(address) is public


@pytest.mark.parametrize("host,address", [
    ("10.0.0.5", "10.0.0.5"), ("127.1", "127.0.0.1"), ("2130706433", "127.0.0.1"), ("0x7f.1", "127.0.0.1"),
    ("[::1]", "::1"), ("relay.example", None), ("", None),
])
def test_literal_addresses(plugin, host, address):
    found = plugin._literal_address(host)
    assert (str(found) if found is not None else None) == address


# The public-only connector, against the real aiohttp (skipped where it isn't installed).


@pytest.fixture
def real_plugin(monkeypatch):
    pytest.importorskip("aiohttp")
    _install(monkeypatch, World(), real_aiohttp=True)
    for name in list(os.environ):
        if name.lower().endswith("_proxy"):
            monkeypatch.delenv(name)
    monkeypatch.setenv("no_proxy", "*")  # and never the system's proxy settings
    return load_function(monkeypatch)


async def _post_through_safe_session(plugin, url):
    sessions = plugin._Sessions()
    try:
        return await plugin._post(sessions.get(False), url, b"x", {}, 5)
    finally:
        await sessions.close()


@pytest.mark.parametrize("host", ["127.0.0.1", "localhost", "127.1", "[::1]", "[::ffff:127.0.0.1]"])
def test_connector_refuses_addresses_that_are_not_public(real_plugin, host):
    async def run():
        connections = []
        server = await asyncio.start_server(lambda reader, writer: connections.append(writer.close()), "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        try:
            with pytest.raises(ValueError):
                await _post_through_safe_session(real_plugin, "https://%s:%d/v1/push/x" % (host, port))
        finally:
            server.close()
        return connections

    assert asyncio.run(run()) == []


@pytest.mark.parametrize("proxy_host", ["127.0.0.1", "localhost"])
def test_connector_lets_the_admins_proxy_through(real_plugin, monkeypatch, proxy_host):
    async def run():
        lines = []

        async def proxy(reader, writer):
            lines.append(await reader.readline())
            writer.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
            await writer.drain()
            writer.close()

        server = await asyncio.start_server(proxy, "127.0.0.1", 0)
        monkeypatch.delenv("no_proxy")
        monkeypatch.setenv("https_proxy", "http://%s:%d" % (proxy_host, server.sockets[0].getsockname()[1]))
        try:
            with pytest.raises(Exception) as caught:
                await _post_through_safe_session(real_plugin, "https://relay.example/v1/push/x")
        finally:
            server.close()
        return lines, caught.value

    lines, error = asyncio.run(run())
    assert lines == [b"CONNECT relay.example:443 HTTP/1.1\r\n"]
    assert not isinstance(error, ValueError)


def test_resolver_checks_every_answer_it_connects_to(real_plugin, monkeypatch):
    import aiohttp

    answers = {
        "public.example": ["93.184.216.34", "2606:2800:220:1::"],
        "rebound.example": ["93.184.216.34", "10.0.0.1"],
        "nat64.example": ["64:ff9b::a00:1"],
        "proxy.example": ["10.0.0.9"],
        "empty.example": [],
    }

    class Answers:
        async def resolve(self, host, port=0, family=socket.AF_INET):
            return [{"hostname": host, "host": a, "port": port, "family": 0, "proto": 0, "flags": 0}
                    for a in answers[host.rstrip(".").lower()]]

        async def close(self):
            pass

    monkeypatch.setattr(aiohttp, "ThreadedResolver", Answers)
    resolver = real_plugin._public_classes()[1]()

    async def run():
        found = await resolver.resolve("public.example", 443)
        assert [entry["host"] for entry in found] == answers["public.example"]
        for host in ("rebound.example", "nat64.example", "proxy.example", "empty.example"):
            with pytest.raises(ValueError):
                await resolver.resolve(host, 443)
        token = real_plugin._PROXY_HOST.set("proxy.example")
        try:  # The admin's own proxy may well be on a private address.
            assert await resolver.resolve("Proxy.Example.", 3128)
            with pytest.raises(ValueError):
                await resolver.resolve("rebound.example", 443)
        finally:
            real_plugin._PROXY_HOST.reset(token)

    asyncio.run(run())


@pytest.mark.parametrize(
    "endpoint",
    [
        "http://relay.example/v1/push/x",
        "https://user@relay.example/v1/push/x",
        "https://relay.example\\@10.0.0.1/v1/push/x",
        "https://relay.example:99999/v1/push/x",
        "https://relay.example/v1/push/é",
        "ftp://relay.example/x",
    ],
)
def test_malformed_endpoints_never_reach_the_network(world, fn, endpoint):
    phone = Device(origin="any")
    phone.entry["endpoint"] = endpoint
    world.subscribe("u1", phone)
    dispatch(fn, **finished())
    assert world.posts == [] and world.validated == []


# Robustness


def test_failures_never_escape_and_logs_stay_clean(world, fn, caplog):
    caplog.set_level(logging.DEBUG)
    slow, broken, fine = Device(origin="any"), Device(origin="any"), Device(origin="any")
    world.subscribe("u1", slow, broken, fine)
    world.responses[slow.endpoint] = asyncio.TimeoutError()
    world.responses[broken.endpoint] = OSError("connection refused")
    dispatch(fn, **finished())
    status = world.status("u1")
    assert status[slow.sid]["err"] == "timeout" and status[slow.sid]["code"] is None
    assert status[broken.sid]["err"] == "network"
    assert status[fine.sid]["code"] == 201

    for name, data in [
        ("chat.finished", {"user_id": 5, "chat_id": None}),
        ("chat.finished", "not a dict"),
        ("message.created", {"channel_id": "nope"}),
        ("function.valves_updated", {"scope": "user"}),
        ("something.else", {}),
    ]:
        dispatch(fn, name=name, data=data if isinstance(data, dict) else None, subject={"id": FID})

    async def odd_calls():
        await fn.event(None)
        await fn.event("chat.finished", "chat.finished")
        await fn.event({"event": "chat.finished", "data": [1, 2]})
        await fn._wait_idle()

    asyncio.run(odd_calls())

    world.fail.update({"get_user_valves", "get_message"})
    dispatch(fn, **finished())
    dispatch(fn, **valves_updated())
    channel_world(world)
    dispatch(fn, **posted(world))

    logs = caplog.text
    for device in (slow, broken, fine):
        for secret in (device.endpoint, device.entry["p256dh"], device.entry["auth"], device.sid):
            assert secret not in logs
    assert "three" not in logs and "secret details" not in logs and "database is down" not in logs


# Bursts and rate limits


async def handle(fn, name, data=None, actor=None, subject=None, req=None, run_id="evt"):
    """Hands the function an event without waiting for its sends."""
    event = {"id": run_id, "event": name, "data": data, "actor": actor, "subject": subject}
    await fn.event(event, name, req, FID)


async def posts(world, count, device=None):
    """Waits until `count` pushes have left, to `device` if one is given."""
    async with asyncio.timeout(3600):
        while len(world.posts if device is None else world.posts_to(device)) < count:
            world.posted.clear()
            await world.posted.wait()


def answers(*outcomes):
    """Each outcome once, then the last one for good."""
    left = list(outcomes)
    return lambda: left.pop(0) if len(left) > 1 else left[0]


@pytest.mark.parametrize("name", ["automation.run_completed", "automation.run_failed"])
def test_a_burst_of_runs_nobody_subscribed_to_takes_no_room(world, fn, plugin, monkeypatch, name):
    monkeypatch.setattr(plugin, "MAX_PENDING_JOBS", 2)
    phone = Device(origin="any")
    automation_world(world, phone, events=("reply",))

    async def run():
        for i in range(5):
            await handle(fn, **ran(name=name), run_id="run%d" % i)
        assert not fn._tasks
        await handle(fn, **finished())
        await fn._wait_idle()

    asyncio.run(run())
    assert [phone.open(post)["k"] for post in world.posts] == ["reply"]


def test_a_burst_of_runs_somebody_subscribed_to_leaves_room_and_goes_one_at_a_time(
    world, fn, plugin, monkeypatch
):
    monkeypatch.setattr(plugin, "MAX_PENDING_JOBS", 3)
    monkeypatch.setattr(plugin, "MAX_PENDING_TASK_JOBS", 2, raising=False)
    phone = Device(origin="any")
    automation_world(world, phone)

    async def run():
        world.gate = asyncio.Event()
        for i in range(5):
            await handle(fn, **ran(), run_id="run%d" % i)
        await handle(fn, **finished())
        await posts(world, 2)
        await asyncio.sleep(1)
        # The second run waits for the first; the reply does not.
        assert sorted(phone.open(post)["k"] for post in world.posts) == ["cron", "reply"]
        world.gate.set()
        await fn._wait_idle()

    asyncio.run(run())
    assert sorted(phone.open(post)["dk"] for post in world.posts) == [
        "chat:c1:m1", "cron:auto1:run0", "cron:auto1:run1",
    ]


def test_replies_and_scheduled_tasks_leave_each_other_room(world, fn, plugin, monkeypatch):
    monkeypatch.setattr(plugin, "MAX_PENDING_JOBS", 5)
    monkeypatch.setattr(plugin, "MAX_PENDING_TASK_JOBS", 2)
    phone = Device(origin="any")
    automation_world(world, phone)

    async def run():
        world.gate = asyncio.Event()
        for i in range(3):
            await handle(fn, **finished(msg="m%d" % i))
        for i in range(3):
            await handle(fn, **ran(), run_id="run%d" % i)
        world.gate.set()
        await fn._wait_idle()

    asyncio.run(run())
    assert sorted(phone.open(post)["dk"] for post in world.posts) == [
        "chat:c1:m0", "chat:c1:m1", "chat:c1:m2", "cron:auto1:run0", "cron:auto1:run1",
    ]


def test_a_device_test_goes_out_while_everything_else_waits(world, fn, plugin, monkeypatch):
    monkeypatch.setattr(plugin, "MAX_PENDING_JOBS", 1)
    monkeypatch.setattr(plugin, "SEND_CONCURRENCY", 1)
    busy, tested = Device(origin="any"), Device(test={"nonce": "nonce-0001", "at": int(time.time())})
    world.subscribe("u1", busy)
    world.subscribe("u2", tested)

    async def run():
        world.gate = asyncio.Event()
        await handle(fn, **finished())
        await posts(world, 1, busy)
        await handle(fn, **valves_updated(user="u2"))
        await posts(world, 1, tested)
        world.gate.set()
        await fn._wait_idle()

    asyncio.run(run())


def test_a_rate_limited_push_is_sent_again(world, fn):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    world.responses[phone.endpoint] = answers((429, {"Retry-After": "5"}), 429, 201)
    dispatch(fn, **finished())
    assert [phone.open(post)["dk"] for post in world.posts] == ["chat:c1:m1"] * 3
    assert world.clock == 5 + 2  # What the endpoint asked for, then the function's own wait.
    assert world.status("u1")[phone.sid]["err"] is None


@pytest.mark.parametrize("answer", [429, (429, {"Retry-After": "3600"}), (429, {"Retry-After": "soon"})])
def test_a_push_that_stays_rate_limited_is_given_up(world, fn, answer):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    world.responses[phone.endpoint] = answer
    dispatch(fn, **finished())
    assert world.clock <= 60
    assert world.status("u1")[phone.sid]["err"] == "rate_limited"
    # An endpoint that asks for more than that is not asked twice.
    asks_too_much = answer == (429, {"Retry-After": "3600"})
    assert (len(world.posts) == 1) == asks_too_much


@pytest.mark.parametrize("asks, least, most", [
    (lambda: formatdate(time.time() + 30, usegmt=True), 28, 31),
    (lambda: formatdate(time.time() - 30, usegmt=True), 1, 1),
    (lambda: formatdate(time.time() + 3600, usegmt=True), None, 0),
    (lambda: "9" * 10, None, 0),
    (lambda: "9" * 5000, None, 0),
    (lambda: "0" * 9 + "1", 1, 1),
    (lambda: "0" * 5000 + "5", 5, 5),
    (lambda: "0" * 12, 1, 1),  # Asks for nothing: the function's own wait.
])
def test_retry_after_may_be_a_date_or_any_number(world, fn, asks, least, most):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    world.responses[phone.endpoint] = answers((429, {"Retry-After": asks()}), 201)
    dispatch(fn, **finished())
    assert len(world.posts) == (1 if least is None else 2)
    assert (least or 0) <= world.clock <= most


def test_time_waited_in_line_counts_towards_retry_after(world, fn):
    phone = Device(origin="any")
    world.subscribe("u1", phone)
    asked = (429, {"Retry-After": "40"})
    world.responses[phone.endpoint] = answers(asked, asked, 201)

    async def run():
        await handle(fn, **finished())
        await handle(fn, **finished(msg="m2"))
        await fn._wait_idle()

    asyncio.run(run())
    assert len(world.posts) == 4 and world.clock == 40


@pytest.mark.parametrize("timeout_s, takes", [(5, 0), (10, 6), (15, 12), (60, 50)])
def test_a_rate_limited_test_is_settled_before_conduit_stops_waiting(world, fn, timeout_s, takes):
    phone = Device(test={"nonce": "nonce-0001", "at": int(time.time())})
    world.subscribe("u1", phone)
    world.responses[phone.endpoint] = 429
    world.takes[phone.endpoint] = takes
    dispatch(fn, **valves_updated(), admin={"timeout_s": timeout_s})
    assert world.clock <= 10
    status = world.status("u1")[phone.sid]
    assert (status["err"], status["nonce"]) == ("timeout" if takes > 10 else "rate_limited", "nonce-0001")


def test_a_tests_time_covers_waiting_for_its_turn(world, fn, plugin, monkeypatch):
    monkeypatch.setattr(plugin, "TEST_CONCURRENCY", 1)
    fn.valves = fn.Valves(timeout_s=60)
    phones = [Device(test={"nonce": "nonce-0001", "at": int(time.time())}) for _ in range(2)]
    for user, phone in zip(("u1", "u2"), phones):
        world.subscribe(user, phone)
        world.takes[phone.endpoint] = 50

    async def run():
        await handle(fn, **valves_updated(user="u1"))
        await handle(fn, **valves_updated(user="u2"))
        await fn._wait_idle()

    asyncio.run(run())
    assert world.clock <= 10
    for user, phone in zip(("u1", "u2"), phones):
        assert world.status(user)[phone.sid]["err"] == "timeout"


def test_a_tests_time_leaves_some_to_store_its_result(world, fn, plugin, monkeypatch):
    # Conduit reads the result 20 seconds after it asked for the test.
    phone = Device(test={"nonce": "nonce-0001", "at": int(time.time())})
    world.subscribe("u1", phone)
    world.takes[phone.endpoint] = 50
    write = plugin._update_user_valves_locked

    async def slow_write(*args):
        await asyncio.sleep(5)
        return await write(*args)

    monkeypatch.setattr(plugin, "_update_user_valves_locked", slow_write)
    dispatch(fn, **valves_updated(), admin={"timeout_s": 60})
    assert world.status("u1")[phone.sid]["err"] == "timeout"
    assert world.clock <= 15


@pytest.mark.parametrize("older, recorded", [(201, 403), (503, 403), (410, 410)])
def test_only_the_test_a_device_asked_for_last_is_recorded(world, fn, older, recorded):
    now = int(time.time())
    phone = Device(test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)
    first = asyncio.Event()

    async def run():
        world.gate = first
        await handle(fn, **valves_updated())
        await posts(world, 1)
        before = set(fn._tasks)
        # Asked again while the first is still out; this one is answered first.
        phone.entry["test"] = {"nonce": "nonce-0002", "at": now}
        world.subscribe("u1", phone)
        world.gate = None
        world.responses[phone.endpoint] = 403
        await handle(fn, **valves_updated())
        await asyncio.gather(*set(fn._tasks) - before)
        world.responses[phone.endpoint] = older
        first.set()
        await fn._wait_idle()

    asyncio.run(run())
    assert len(world.posts) == 2
    status = world.status("u1")[phone.sid]
    assert (status["code"], status["nonce"]) == (recorded, "nonce-0002")


@pytest.mark.parametrize("late", ["an older test", "a reply"])
def test_nothing_replaces_why_a_test_removed_its_device(world, fn, late):
    now = int(time.time())
    phone = Device(origin="any", test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)
    first = asyncio.Event()

    async def run():
        world.gate = first
        await handle(fn, **(valves_updated() if late == "an older test" else finished()))
        await posts(world, 1)
        before = set(fn._tasks)
        phone.entry["test"] = {"nonce": "nonce-0002", "at": now}
        world.subscribe("u1", phone)
        world.gate = None
        world.responses[phone.endpoint] = 410
        await handle(fn, **valves_updated())
        await asyncio.gather(*set(fn._tasks) - before)
        world.responses[phone.endpoint] = 503
        first.set()
        await fn._wait_idle()

    asyncio.run(run())
    assert world.stored("u1") == [] and len(world.posts) == 2
    status = world.status("u1")[phone.sid]
    assert (status["err"], status["nonce"]) == ("gone", "nonce-0002")


def test_a_device_registered_again_has_its_own_test_result(world, fn):
    now = int(time.time())
    phone = Device(test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)
    world.responses[phone.endpoint] = 410
    dispatch(fn, **valves_updated())
    assert world.status("u1")[phone.sid]["nonce"] == "nonce-0001"
    for nonce, answer, err in (("nonce-0002", 410, "gone"), ("nonce-0003", 201, None)):
        phone.entry["test"] = {"nonce": nonce, "at": now}
        world.subscribe("u1", phone, status=world.status("u1"))
        world.responses[phone.endpoint] = answer
        dispatch(fn, **valves_updated())
        status = world.status("u1")[phone.sid]
        assert (status["err"], status["nonce"]) == (err, nonce)


@pytest.mark.parametrize("earlier", [410, 201])
def test_a_malformed_registration_says_so_after_an_earlier_test(world, fn, earlier):
    now = int(time.time())
    phone = Device(test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)
    world.responses[phone.endpoint] = earlier
    dispatch(fn, **valves_updated())
    phone.entry.update(p256dh="short", test={"nonce": "nonce-0002", "at": now})
    world.subscribe("u1", phone, status=world.status("u1"))
    dispatch(fn, **valves_updated())
    status = world.status("u1")[phone.sid]
    # Conduit reads a result with another test's nonce as none at all.
    assert status["err"] == "invalid" and "nonce" not in status


def test_a_malformed_registration_found_before_a_newer_test_does_not_replace_its_result(
    world, fn, plugin, monkeypatch
):
    later = [0]
    monkeypatch.setattr(
        plugin, "time", SimpleNamespace(time=lambda: time.time() + later[0], monotonic=lambda: world.clock)
    )
    now = int(time.time())
    phone = Device()
    phone.entry["p256dh"], key = "short", phone.entry["p256dh"]
    slow = Device(host="nas.example", test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone, slow)
    first = asyncio.Event()

    async def run():
        # Finds the phone malformed, and waits for the other device's test.
        world.gate = first
        await handle(fn, **valves_updated())
        await posts(world, 1)
        before = set(fn._tasks)
        later[0] = 5
        phone.entry.update(p256dh=key, test={"nonce": "nonce-0002", "at": now})
        world.subscribe("u1", phone, slow)
        world.gate = None
        world.responses[phone.endpoint] = 410
        await handle(fn, **valves_updated())
        await asyncio.gather(*set(fn._tasks) - before)
        first.set()
        await fn._wait_idle()

    asyncio.run(run())
    status = world.status("u1")[phone.sid]
    assert (status["err"], status["nonce"]) == ("gone", "nonce-0002")


def test_a_test_held_back_as_its_device_went_says_so(world, fn):
    # An older test finds the device gone, and so ends the one asked for last.
    now = int(time.time())
    phone = Device(test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)

    def gone_as_it_asks_again():
        phone.entry["test"] = {"nonce": "nonce-0002", "at": now}
        world.subscribe("u1", phone)
        return 410

    world.responses[phone.endpoint] = gone_as_it_asks_again
    dispatch(fn, **valves_updated())
    dispatch(fn, **valves_updated())
    assert world.stored("u1") == [] and len(world.posts) == 1
    status = world.status("u1")[phone.sid]
    assert (status["err"], status["nonce"]) == ("gone", "nonce-0002")


def test_a_test_goes_before_another_devices_host_is_looked_up(world, fn, plugin, monkeypatch):
    other, phone = Device(host="other.example"), Device(test={"nonce": "nonce-0001", "at": int(time.time())})
    world.subscribe("u1", other, phone)
    sent = {}
    monkeypatch.setattr(plugin, "_check_public_endpoint", lambda url: sent.update({url: len(world.posts)}) or True)
    dispatch(fn, **valves_updated())
    assert sent == {phone.endpoint: 0, other.endpoint: 1}


# What the app may save while a push waits.
CHANGES = {
    "unsubscribed": None,
    "turned off": {"events": ["channel"]},
    "Conduit only": {"origin": "conduit"},
    "moved": {"endpoint": "https://relay.example/v1/push/elsewhere"},
}


@pytest.mark.parametrize("change", CHANGES)
def test_a_push_is_not_sent_again_to_a_device_that_changed_its_mind(world, fn, change):
    phone = Device(origin="any")
    world.subscribe("u1", phone)

    def refuses():
        changed = CHANGES[change]
        world.subscribe("u1", raw=[] if changed is None else [{**phone.entry, **changed}])
        return 429

    world.responses[phone.endpoint] = refuses
    dispatch(fn, **finished())
    assert [post.url for post in world.posts] == [phone.endpoint]


@pytest.mark.parametrize("change", [change for change in CHANGES if change != "Conduit only"])
def test_a_calendar_push_is_not_sent_again_to_a_device_that_changed_its_mind(world, fn, change):
    phone = Device(events=["calendar"])
    world.subscribe("u1", phone)

    def fails():
        changed = CHANGES[change]
        world.subscribe("u1", raw=[] if changed is None else [{**phone.entry, **changed}])
        return 503

    world.responses[phone.endpoint] = fails
    dispatch(fn, **alerted(start=in_seconds(900)))
    assert [post.url for post in world.posts] == [phone.endpoint]


def test_a_run_waiting_in_line_goes_by_the_subscription_as_it_is_then(world, fn):
    phone = Device(origin="any")
    automation_world(world, phone)

    async def run():
        world.gate = asyncio.Event()
        for i in range(2):
            await handle(fn, **ran(), run_id="run%d" % i)
        await posts(world, 1)
        phone.entry["events"] = ["reply"]
        world.subscribe("u1", phone)
        world.gate.set()
        await fn._wait_idle()

    asyncio.run(run())
    assert [phone.open(post)["dk"] for post in world.posts] == ["cron:auto1:run0"]


def test_an_ordinary_save_does_not_end_a_running_test(world, fn):
    phone = Device(test={"nonce": "nonce-0001", "at": int(time.time())})
    world.subscribe("u1", phone)

    def refuses_once():
        world.responses[phone.endpoint] = 201
        del phone.entry["test"]
        world.subscribe("u1", phone)
        return 429

    world.responses[phone.endpoint] = refuses_once
    dispatch(fn, **valves_updated())
    assert len(world.posts) == 2
    assert world.status("u1")[phone.sid]["nonce"] == "nonce-0001"


@pytest.mark.parametrize("other", ["blocked", "invalid", "a reply"])
def test_a_removed_devices_test_result_outlives_what_is_recorded_next(world, fn, plugin, monkeypatch, other):
    phone = Device(test={"nonce": "nonce-0001", "at": int(time.time())})
    second = Device(host="nas.example", origin="any")
    if other == "invalid":
        second.entry["p256dh"] = "short"
    world.subscribe("u1", phone, second)
    world.responses[phone.endpoint] = 410
    if other == "blocked":
        world.dns["nas.example"] = ["10.0.0.5"]
    dispatch(fn, **valves_updated())
    if other == "a reply":
        dispatch(fn, **finished())
    assert phone.sid not in [entry["sid"] for entry in world.stored("u1")]
    result = world.status("u1")[phone.sid]
    assert (result["err"], result["nonce"]) == ("gone", "nonce-0001")
    assert second.sid in world.status("u1")

    # An hour later it is forgotten, as the device is.
    monkeypatch.setattr(plugin, "time", SimpleNamespace(time=lambda: time.time() + 3700, monotonic=lambda: world.clock))
    dispatch(fn, **valves_updated())
    assert phone.sid not in world.status("u1")


def test_another_push_does_not_replace_what_a_recent_test_ended_with(world, fn):
    now = int(time.time())
    phone = Device(origin="any", test={"nonce": "nonce-0001", "at": now})
    world.subscribe("u1", phone)
    dispatch(fn, **valves_updated())
    tested = world.status("u1")
    assert tested[phone.sid]["err"] is None
    world.responses[phone.endpoint] = 503
    dispatch(fn, **finished())
    assert world.status("u1") == tested

    # Also after an ordinary save, which drops the entry's test.
    del phone.entry["test"]
    world.subscribe("u1", phone, status=tested)
    dispatch(fn, **finished(msg="m2"))
    assert world.status("u1") == tested

    # Once the test is old, the record is the last push's again.
    old = {phone.sid: {**tested[phone.sid], "at": now - 2 * 3600}}
    world.subscribe("u1", phone, status=old)
    dispatch(fn, **finished(msg="m3"))
    assert world.status("u1")[phone.sid]["err"] == "server_error"

    # A device that is gone is removed, and its record says so.
    world.subscribe("u1", phone, status=tested)
    world.responses[phone.endpoint] = 410
    dispatch(fn, **finished(msg="m4"))
    assert world.stored("u1") == [] and world.status("u1")[phone.sid]["err"] == "gone"


def test_the_account_is_read_again_for_each_device(world, fn):
    # Archived once the first device's push has left: the second gets none,
    # and only the first has a status.
    first, second = Device(origin="any"), Device(origin="any")
    world.subscribe("u1", first, second)
    archive_after = iter([False, True])
    world.after_user_read = lambda: next(archive_after, False) and world.archived.add("u1")
    dispatch(fn, **finished())
    assert [post.url for post in world.posts] == [first.endpoint]
    assert set(world.status("u1")) == {first.sid}


def test_a_test_given_back_late_leaves_a_newer_claim_alone(plugin, fn, monkeypatch):
    monkeypatch.setattr(plugin, "NONCE_MEMORY", 1)
    entry = Device(test={"nonce": "nonce-0001", "at": 1}).entry
    older, other, newer = (plugin._parse_subscription(dict(entry))[1] for _ in range(3))
    assert fn._claim_nonce("u1", older)
    assert fn._claim_nonce("u2", other)  # The memory is full: the first claim is forgotten.
    assert fn._claim_nonce("u1", newer)
    fn._release_nonce("u1", older)
    assert not fn._claim_nonce("u1", older)
    fn._release_nonce("u1", newer)
    assert fn._claim_nonce("u1", older)


def test_event_returns_before_sending(world, fn):
    phone = Device(origin="any")
    world.subscribe("u1", phone)

    async def run():
        world.gate = asyncio.Event()
        args = finished()
        await fn.event(
            {"event": "chat.finished", "data": args["data"], "actor": args["actor"], "subject": args["subject"]},
            "chat.finished", None, FID,
        )
        assert fn._tasks and world.writes == []
        world.gate.set()
        await fn._wait_idle()

    asyncio.run(run())
    assert len(world.posts) == 1 and world.status("u1")[phone.sid]["code"] == 201
