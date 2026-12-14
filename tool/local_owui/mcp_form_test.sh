#!/usr/bin/env bash
# Checks the fake model's `book_berth` (fake_mcp_form.py) against the MCP
# client Open WebUI itself uses: a form, a page to open and a form no
# client can draw each reach the client's elicitation callback, and the
# tool's result says how it was answered. The log keeps field names only.
#
#   tool/local_owui/mcp_form_test.sh
#
# Needs the rig's venv (owui.sh setup), for its `mcp` package; reaches
# nothing but the fake model it starts on a free local port and stops.
set -euo pipefail
tool=$(cd "$(dirname "$0")" && pwd)

version=$(sed -n 's/^OWUI_VERSION=//p' "$tool/owui.sh")
if [ "$(uname)" = Darwin ]; then
  default_cache="$HOME/Library/Caches/conduit-dev"
else
  default_cache="${XDG_CACHE_HOME:-$HOME/.cache}/conduit-dev"
fi
venv=${CONDUIT_OWUI_VENV:-${CONDUIT_DEV_CACHE:-$default_cache}/owui-$version}
if [ ! -x "$venv/bin/python" ]; then
  echo "mcp_form: no venv at $venv (run owui.sh setup)"; exit 2
fi

dir=$(mktemp -d)
# The server's own exit status (143, stopped) must not become this script's.
trap 'kill "${s:-}" 2>/dev/null; wait "${s:-}" 2>/dev/null || true; rm -rf "${dir:?}"' EXIT
port=$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
python3 -I "$tool/fake_model.py" --port "$port" --log "$dir/log.jsonl" > "$dir/server.out" 2>&1 &
s=$!
for _ in $(seq 50); do
  python3 -I -c "import socket; socket.create_connection(('127.0.0.1', $port), 0.2)" 2> /dev/null && break
  sleep 0.1
done
url="http://127.0.0.1:$port/mcp"
failures=0

# Runs one call; prints the client's JSON.
ask() { "$venv/bin/python" -I "$tool/mcp_form_client.py" "$url" "$1" "$2"; }

# Checks the client's JSON on stdin with a Python expression over `out`.
# Fed by `< <(ask ...)`, not a pipe, so that it runs in this shell and
# counts its failure.
expect() {
  local name=$1 expr=$2 out
  out=$(cat)
  if python3 -I -c "import json, sys; out = json.loads(sys.argv[1]); sys.exit(0 if ($expr) else 1)" "$out"; then
    echo "ok    $name"
  else
    echo "FAIL  $name: $out"; failures=$((failures + 1))
  fi
}

expect 'a form reaches the client and its accept comes back' \
  "out['asked'][0]['mode'] == 'form'
   and sorted(out['asked'][0]['requestedSchema']['properties']) == sorted(['berth', 'vessel', 'contact', 'arrival', 'eta', 'crew', 'draught', 'pilot', 'services'])
   and out['result'][0].startswith('The berth desk got: accept')
   and '\"vessel\": \"Kite\"' in out['result'][0]" < <(ask form accept)
expect 'a declined form says so' \
  "out['result'] == ['The berth desk got: decline']" < <(ask form decline)
expect 'a page to open reaches the client as URL mode' \
  "out['asked'][0]['mode'] == 'url'
   and out['asked'][0]['url'] == 'http://127.0.0.1:$port/page/berth-agreement'
   and out['result'] == ['The berth desk got: accept']" < <(ask link accept)
expect 'a form with a nested field reaches the client as it is' \
  "out['asked'][0]['requestedSchema']['properties']['mooring']['type'] == 'object'
   and out['result'] == ['The berth desk got: cancel']" < <(ask odd cancel)

# Open WebUI offers an MCP server's tools to the model as `<server id>_<tool>`
# (utils/middleware.py); the model must call the name it was offered.
offered=$(python3 -I - "http://127.0.0.1:$port/v1/chat/completions" <<'PY'
import json, sys, urllib.request
tools = [{'type': 'function', 'function': {'name': n, 'parameters': {'type': 'object'}}}
         for n in ('harbour_show_tides', 'harbour_book_berth')]
body = json.dumps({'model': 'fake-model', 'stream': False, 'tools': tools,
                   'messages': [{'role': 'user', 'content': 'berth'}]}).encode()
request = urllib.request.Request(sys.argv[1], body, {'Content-Type': 'application/json'})
answer = json.load(urllib.request.urlopen(request))
calls = answer['choices'][0]['message'].get('tool_calls') or []
print(' '.join(c['function']['name'] for c in calls) or 'none')
PY
)
if [ "$offered" = harbour_book_berth ]; then echo 'ok    "berth" calls the tool by the name Open WebUI offers'; else
  echo "FAIL  \"berth\" calls the tool by the name Open WebUI offers ($offered)"; failures=$((failures + 1)); fi

page=$(python3 -I -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:$port/page/berth-agreement').status)")
if [ "$page" = 200 ]; then echo 'ok    the page to open is served'; else
  echo "FAIL  the page to open is served ($page)"; failures=$((failures + 1)); fi

if python3 -I - "$dir/log.jsonl" <<'EOF'
import json, sys
forms = [json.loads(l)['mcp_form'] for l in open(sys.argv[1]) if '"mcp_form"' in l]
assert [f['action'] for f in forms] == ['accept', 'decline', 'accept', 'cancel'], forms
assert forms[0]['fields'] == ['berth', 'crew', 'pilot', 'services', 'vessel'], forms
assert 'Kite' not in open(sys.argv[1]).read()
EOF
then echo 'ok    the log keeps the actions and field names, not the values'; else
  echo 'FAIL  the log keeps the actions and field names, not the values'; failures=$((failures + 1)); fi

if [ "$failures" = 0 ]; then echo 'mcp_form: all ok'; exit 0; fi
echo "mcp_form: $failures failed"; exit 1
