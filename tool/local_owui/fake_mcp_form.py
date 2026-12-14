"""`book_berth`: an MCP tool on fake_model.py's `/mcp` that asks the person
for input in the middle of its call (MCP `elicitation/create`), so a client's
form for an Open WebUI MCP server can be tried on the local rig.

Its `tools/call` answers as an event stream: first the request for input,
then, once the client has answered that request (a separate POST of the
JSON-RPC response, which gets 202), the tool's result saying what came
back. The call's `kind` picks the request:

- "form": a form with one field of each kind Open WebUI's web form draws;
- "link": URL mode, a page on this server to open (`/page/berth-agreement`);
- "odd": a form with a nested object, which no client can draw.

Everything here is invented. The log gets the action and the names of the
fields answered, never their values.
"""

import json
import threading
import time
import uuid

TOOL = {
    'name': 'book_berth',
    'description': 'Books a synthetic berth, asking the person for the details.',
    'inputSchema': {
        'type': 'object',
        'properties': {'kind': {'type': 'string', 'enum': ['form', 'link', 'odd']}},
    },
}

AGREEMENT_PATH = '/page/berth-agreement'
AGREEMENT_PAGE = (
    '<!doctype html><html><head><title>Berth agreement</title></head>'
    '<body><h1>Berth agreement</h1><p>A synthetic page: there is nothing to sign.</p>'
    '</body></html>'
)

FORM = {
    'type': 'object',
    'properties': {
        'berth': {
            'type': 'string', 'title': 'Berth', 'description': 'Where the boat ties up.',
            'enum': ['north', 'south', 'east'],
            'enumNames': ['North Mole', 'South Quay', 'East Pier'], 'default': 'south',
        },
        'vessel': {'type': 'string', 'title': 'Vessel name', 'minLength': 2, 'maxLength': 40},
        'contact': {'type': 'string', 'title': 'Skipper email', 'format': 'email'},
        'arrival': {'type': 'string', 'title': 'Arrival date', 'format': 'date'},
        'eta': {'type': 'string', 'title': 'Arrival time', 'format': 'date-time'},
        'crew': {'type': 'integer', 'title': 'Crew', 'minimum': 1, 'maximum': 12, 'default': 2},
        'draught': {'type': 'number', 'title': 'Draught (m)', 'minimum': 0.5, 'maximum': 9.5},
        'pilot': {'type': 'boolean', 'title': 'Needs a pilot', 'default': False},
        'services': {
            'type': 'array', 'title': 'Services', 'maxItems': 3,
            'items': {'anyOf': [
                {'const': 'water', 'title': 'Fresh water'},
                {'const': 'power', 'title': 'Shore power'},
                {'const': 'fuel', 'title': 'Fuel'},
                {'const': 'waste', 'title': 'Waste pump-out'},
            ]},
        },
    },
    'required': ['berth', 'vessel'],
}

ODD_FORM = {
    'type': 'object',
    'properties': {
        'vessel': {'type': 'string', 'title': 'Vessel name'},
        'mooring': {
            'type': 'object', 'title': 'Mooring',
            'properties': {'bow': {'type': 'string'}, 'stern': {'type': 'string'}},
        },
    },
}

# Longer than Open WebUI waits for an answer (240 s at most).
WAIT_SECONDS = 250

_lock = threading.Lock()
_waiting = {}


def offered_name(tool_names):
    """The name the model is offered `book_berth` under, if it is: Open WebUI
    names an MCP server's tools `<server id>_<tool>` (`utils/middleware.py`,
    `f'{server_id}_{tool_spec["name"]}'`); a direct fixture offers it bare."""
    name = TOOL['name']
    return next((n for n in tool_names if n == name or (n or '').endswith('_' + name)), None)


def is_call(request):
    """Whether [request] (one JSON-RPC message) calls `book_berth`."""
    return (isinstance(request, dict) and request.get('method') == 'tools/call'
            and (request.get('params') or {}).get('name') == TOOL['name'])


def take_answer(request):
    """Takes a client's answer to a request for input this server sent:
    True when [request] was one."""
    if not isinstance(request, dict) or 'method' in request:
        return False
    with _lock:
        slot = _waiting.get(request.get('id'))
    if slot is None:
        return False
    slot['answer'] = request
    slot['done'].set()
    return True


def request_params(kind, origin):
    """The `elicitation/create` params for a call of [kind]."""
    if kind == 'link':
        return {'mode': 'url', 'message': 'Read the berth agreement before you arrive.',
                'url': origin + AGREEMENT_PATH, 'elicitationId': 'berth-' + uuid.uuid4().hex[:8]}
    return {'mode': 'form', 'message': 'Which berth, and for which boat?',
            'requestedSchema': ODD_FORM if kind == 'odd' else FORM}


def result_text(answer):
    """The tool's result for the client's [answer] (a JSON-RPC response, or
    None when none came)."""
    if answer is None:
        return 'The berth desk had no answer.'
    if 'error' in answer:
        return 'The berth desk was refused: ' + str((answer['error'] or {}).get('message', ''))
    result = answer.get('result') or {}
    action = result.get('action')
    content = result.get('content')
    if action == 'accept' and content:
        return 'The berth desk got: accept ' + json.dumps(content, sort_keys=True)
    return f'The berth desk got: {action}'


def log_entry(answer):
    """What the log keeps of [answer]: no values."""
    result = (answer or {}).get('result') or {}
    if answer is None:
        action = 'none'
    elif 'error' in answer:
        action = 'error'
    else:
        action = result.get('action')
    return {'mcp_form': {'action': action, 'fields': sorted(result.get('content') or {})}}


def call(handler, request, log):
    """Answers a `book_berth` call on [handler]: the request for input, then
    the result. [log] takes one dict for the request log."""
    kind = ((request.get('params') or {}).get('arguments') or {}).get('kind') or 'form'
    origin = f'http://127.0.0.1:{handler.server.server_address[1]}'
    asked = 'berth-form-' + uuid.uuid4().hex
    slot = {'done': threading.Event(), 'answer': None}
    with _lock:
        _waiting[asked] = slot
    handler.send_response(200)
    handler.send_header('Content-Type', 'text/event-stream')
    handler.send_header('Cache-Control', 'no-cache')
    handler.send_header('Connection', 'close')
    handler.end_headers()

    def send(message):
        handler.wfile.write(f'event: message\ndata: {json.dumps(message)}\n\n'.encode())
        handler.wfile.flush()

    try:
        send({'jsonrpc': '2.0', 'id': asked, 'method': 'elicitation/create',
              'params': request_params(kind, origin)})
        deadline = time.monotonic() + WAIT_SECONDS
        while not slot['done'].wait(1):
            if time.monotonic() > deadline:
                break
        answer = slot['answer']
        log(log_entry(answer))
        send({'jsonrpc': '2.0', 'id': request.get('id'), 'result': {
            'content': [{'type': 'text', 'text': result_text(answer)}]}})
    except (BrokenPipeError, ConnectionResetError):
        pass
    finally:
        with _lock:
            _waiting.pop(asked, None)
    handler.close_connection = True


def handle_get(handler):
    """Serves the URL mode page; True when the request was for it."""
    if handler.path.split('?')[0].rstrip('/') != AGREEMENT_PATH:
        return False
    body = AGREEMENT_PAGE.encode()
    handler.send_response(200)
    handler.send_header('Content-Type', 'text/html; charset=utf-8')
    handler.send_header('Content-Length', str(len(body)))
    handler.end_headers()
    handler.wfile.write(body)
    return True
