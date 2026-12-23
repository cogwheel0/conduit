"""Two MCP servers that each need a sign-in of the user's own, and the
service that signs people in to them, for Open WebUI's tools with OAuth 2.1.
Standard library only.

Usage (owui.sh tool-sign-in start runs it):
  python3 -I fake_tool_sign_in.py --port N [--log FILE]

It listens on 127.0.0.1 and calls itself http://localhost:N, so to a web view
it is another site than the server at 127.0.0.1, its cookies included.

- `/ferrydesk/mcp` (tool `ferry_times`) and `/lighthouse/mcp` (tool
  `lamp_state`) are stateless Streamable HTTP servers with JSON answers.
  Each takes only a token issued for it.
- `/authorize` shows a page naming the tool, with Allow (a form, whose POST
  is answered with the redirect) and Decline (a link). Discovery, dynamic
  client registration, PKCE and refresh are there, as Open WebUI needs them.
- Controls:
    GET  /__tools/state   {"signed_in": {...}, "sign_ins"}
    POST /__tools/revoke  every sign-in ends: its tokens are refused, and
                          so is renewing them

The log gets each request's method, path and status, and the names (never
the values) of the credentials that came along: `authorization`, cookies and
`x-` headers. A page of this service must be asked for with none of them.
Everything here is invented.
"""

import argparse
import base64
import hashlib
import html
import json
import secrets
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SCOPE = 'harbour.read'
TOOLS = {
    'ferrydesk': {
        'title': 'Ferry desk',
        'tool': 'ferry_times',
        'description': 'The next ferry departures from a harbour (synthetic).',
        'answer': 'The next ferry leaves the north harbour at 14:20 (a synthetic timetable).',
    },
    'lighthouse': {
        'title': 'Lighthouse',
        'tool': 'lamp_state',
        'description': 'Whether the lighthouse lamp is lit (synthetic).',
        'answer': 'The lamp is lit (a synthetic lamp).',
    },
}
TOKEN_SECONDS = 3600


class State:
    def __init__(self):
        self.lock = threading.Lock()
        self.clients = {}   # client id -> its redirect URIs
        self.pending = {}   # request id of a page shown -> the request
        self.codes = {}     # code -> the request it answers
        self.access = {}    # access token -> (server id, when it ends)
        self.refresh = {}   # refresh token -> server id
        self.sign_ins = 0


STATE = State()


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    log_path = None
    log_lock = threading.Lock()

    def log_message(self, *args):
        pass

    # ------------------------------------------------------------ answers

    def _record(self, status):
        if not self.log_path:
            return
        names = sorted({part.split('=', 1)[0].strip()
                        for value in self.headers.get_all('Cookie') or []
                        for part in value.split(';') if part.strip()})
        entry = {
            'at': time.time(), 'method': self.command,
            'path': urllib.parse.urlsplit(self.path).path, 'status': status,
            'authorization': bool(self.headers.get('Authorization')), 'cookies': names,
            'x_headers': sorted(k.lower() for k in self.headers.keys() if k.lower().startswith('x-')),
        }
        with self.log_lock, open(self.log_path, 'a') as f:
            f.write(json.dumps(entry) + '\n')

    def _send(self, status, body=b'', kind=None, headers=None):
        self._record(status)
        self.send_response(status)
        if kind:
            self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Cache-Control', 'no-store')
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _json(self, status, body, headers=None):
        self._send(status, json.dumps(body).encode(), 'application/json', headers)

    @property
    def origin(self):
        return f'http://localhost:{self.server.server_address[1]}'

    # ----------------------------------------------------------- requests

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        path = url.path.rstrip('/')
        query = dict(urllib.parse.parse_qsl(url.query))
        for server in TOOLS:
            if path == f'/.well-known/oauth-protected-resource/{server}/mcp':
                self._json(200, {
                    'resource': f'{self.origin}/{server}/mcp',
                    'authorization_servers': [self.origin],
                    'scopes_supported': [SCOPE],
                    'bearer_methods_supported': ['header'],
                })
                return
            if path == f'/{server}/mcp':
                self._send(405)  # no server-to-client stream
                return
        if path == '/.well-known/oauth-authorization-server':
            self._json(200, {
                'issuer': self.origin,
                'authorization_endpoint': f'{self.origin}/authorize',
                'token_endpoint': f'{self.origin}/token',
                'registration_endpoint': f'{self.origin}/register',
                'response_types_supported': ['code'],
                'grant_types_supported': ['authorization_code', 'refresh_token'],
                'code_challenge_methods_supported': ['S256'],
                'token_endpoint_auth_methods_supported': ['none', 'client_secret_post'],
                'scopes_supported': [SCOPE],
            })
        elif path == '/authorize':
            self._authorize(query)
        elif path == '/decline':
            request = self._take(query.get('request'))
            if request:
                self._back(request, {'error': 'access_denied',
                                     'error_description': 'The sign-in was declined'})
        elif path == '/__tools/state':
            with STATE.lock:
                held = {s: s in STATE.refresh.values() for s in TOOLS}
                self._json(200, {'signed_in': held, 'sign_ins': STATE.sign_ins})
        else:
            self._json(404, {'error': 'not_found'})

    def do_POST(self):
        raw = self.rfile.read(int(self.headers.get('Content-Length') or 0))
        path = urllib.parse.urlsplit(self.path).path.rstrip('/')
        form = dict(urllib.parse.parse_qsl(raw.decode('utf-8', 'replace')))
        server = path.strip('/').split('/')[0]
        if path == '/register':
            self._register(raw)
        elif path == '/token':
            self._token(form)
        elif path == '/allow':
            request = self._take(form.get('request'))
            if request:
                code = secrets.token_urlsafe(16)
                with STATE.lock:
                    STATE.codes[code] = request
                self._back(request, {'code': code})
        elif path == '/__tools/revoke':
            with STATE.lock:
                STATE.access.clear()
                STATE.refresh.clear()
            self._send(204)
        elif server in TOOLS and path == f'/{server}/mcp':
            self._mcp(server, raw)
        else:
            self._json(404, {'error': 'not_found'})

    # ------------------------------------------------------------ sign-in

    def _authorize(self, q):
        with STATE.lock:
            redirects = STATE.clients.get(q.get('client_id'))
        # A restart forgets its clients. Open WebUI asks this page first, and
        # registers again when the answer names the client.
        if redirects is None:
            self._json(400, {'error': 'invalid_client', 'error_description': 'Unknown client id'})
            return
        server = next((s for s in TOOLS if q.get('resource') == f'{self.origin}/{s}/mcp'), None)
        if (server is None or q.get('redirect_uri') not in redirects or not q.get('state')
                or q.get('response_type') != 'code' or not q.get('code_challenge')
                or q.get('code_challenge_method') != 'S256'):
            self._json(400, {'error': 'invalid_request'})
            return
        request = secrets.token_urlsafe(12)
        with STATE.lock:
            STATE.pending[request] = {**q, 'server': server}
        title = html.escape(TOOLS[server]['title'])
        self._send(200, f'''<!doctype html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}: sign in</title><style>
:root {{ color-scheme: light dark; }}
body {{ font: 17px/1.5 system-ui; margin: 0 auto; max-width: 26rem; padding: 3rem 1.25rem; }}
button, a {{ box-sizing: border-box; display: block; font: inherit; margin: .75rem 0; padding: .75rem;
  text-align: center; width: 100%; }}
</style></head><body><h1>{title}</h1>
<p>A synthetic sign-in. Open WebUI asks to use {title} as Avery.</p>
<form method="post" action="/allow"><input type="hidden" name="request" value="{request}">
<button type="submit">Allow</button></form>
<a href="/decline?request={request}">Decline</a></body></html>'''.encode(), 'text/html; charset=utf-8')

    def _take(self, request_id):
        """The request a shown page was for, once; answers 400 otherwise."""
        with STATE.lock:
            request = STATE.pending.pop(request_id or '', None)
        if request is None:
            self._json(400, {'error': 'invalid_request', 'error_description': 'This page was used'})
        return request

    def _back(self, request, answer):
        query = urllib.parse.urlencode({**answer, 'state': request['state']})
        back = request['redirect_uri']
        self._send(302, headers={'Location': f"{back}{'&' if '?' in back else '?'}{query}"})

    def _register(self, raw):
        try:
            body = json.loads(raw)
            redirects = [u for u in body.get('redirect_uris') or [] if isinstance(u, str)]
        except (ValueError, AttributeError, TypeError):
            redirects = []
        if not redirects:
            self._json(400, {'error': 'invalid_client_metadata'})
            return
        client = 'fake-tool-client-' + secrets.token_hex(4)
        with STATE.lock:
            STATE.clients[client] = redirects
        self._json(201, {
            'client_id': client, 'client_name': body.get('client_name'), 'redirect_uris': redirects,
            'token_endpoint_auth_method': 'none', 'response_types': ['code'],
            'grant_types': ['authorization_code', 'refresh_token'],
        })

    def _token(self, form):
        server = None
        grant = form.get('grant_type')
        with STATE.lock:
            if grant == 'authorization_code':
                request = STATE.codes.pop(form.get('code') or '', None)
                digest = hashlib.sha256((form.get('code_verifier') or '').encode()).digest()
                challenge = base64.urlsafe_b64encode(digest).rstrip(b'=').decode()
                if (request and challenge == request['code_challenge']
                        and form.get('client_id') == request['client_id']
                        and form.get('redirect_uri') == request['redirect_uri']):
                    server = request['server']
                    STATE.sign_ins += 1
            elif grant == 'refresh_token':
                server = STATE.refresh.pop(form.get('refresh_token') or '', None)
            if server:
                access = 'fake-access-' + secrets.token_urlsafe(16)
                refresh = 'fake-refresh-' + secrets.token_urlsafe(16)
                STATE.access[access] = (server, time.monotonic() + TOKEN_SECONDS)
                STATE.refresh[refresh] = server
        if not server:
            self._json(400, {'error': 'invalid_grant'})
            return
        self._json(200, {'access_token': access, 'token_type': 'Bearer', 'scope': SCOPE,
                         'expires_in': TOKEN_SECONDS, 'refresh_token': refresh})

    # ---------------------------------------------------------------- MCP

    def _mcp(self, server, raw):
        token = (self.headers.get('Authorization') or '').removeprefix('Bearer ')
        with STATE.lock:
            owner, ends = STATE.access.get(token, (None, 0))
            allowed = owner == server and time.monotonic() < ends
        if not allowed:
            meta = f'{self.origin}/.well-known/oauth-protected-resource/{server}/mcp'
            self._send(401, headers={
                'WWW-Authenticate': f'Bearer resource_metadata="{meta}", scope="{SCOPE}"'})
            return
        try:
            request = json.loads(raw)
            rid, method = request.get('id'), request.get('method')
        except (ValueError, AttributeError):
            self._json(400, {'error': 'The body is not a JSON-RPC request.'})
            return
        if rid is None:
            self._send(202)
            return
        tool = TOOLS[server]
        params = request.get('params')
        if method == 'initialize':
            result = {
                'protocolVersion': (params if isinstance(params, dict) else {}).get('protocolVersion', '2025-06-18'),
                'capabilities': {'tools': {}}, 'serverInfo': {'name': server, 'version': '1.0'},
            }
        elif method == 'tools/list':
            result = {'tools': [{'name': tool['tool'], 'description': tool['description'],
                                 'inputSchema': {'type': 'object', 'properties': {}}}]}
        elif method == 'tools/call':
            result = {'content': [{'type': 'text', 'text': tool['answer']}], 'isError': False}
        elif method == 'ping':
            result = {}
        else:
            self._json(200, {'jsonrpc': '2.0', 'id': rid,
                             'error': {'code': -32601, 'message': 'Method not found'}})
            return
        self._json(200, {'jsonrpc': '2.0', 'id': rid, 'result': result})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--port', type=int, required=True)
    parser.add_argument('--log')
    args = parser.parse_args()
    Handler.log_path = args.log
    ThreadingHTTPServer(('127.0.0.1', args.port), Handler).serve_forever()


if __name__ == '__main__':
    main()
