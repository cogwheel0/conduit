"""Adds fake_tool_sign_in.py's two MCP servers to the local Open WebUI as
tools with OAuth 2.1, as an admin does under Connectors, or takes them away;
or lets the sign-ins the server holds run out.

Usage: python3 -I tool_sign_in.py --env-file FILE --data DIR --url URL --origin URL on|off|expire

`expire` sets the stored sign-ins' expiry into the past, in the instance's
own database: the server then renews them at its next look, and drops them
when the service refuses (owui.sh revokes them there first).
"""

import argparse
import os
import sqlite3
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from tool_permissions import call, read_env  # noqa: E402

SERVERS = {
    'ferrydesk': ('Ferry desk', 'Synthetic ferry times. Needs a sign-in of its own.'),
    'lighthouse': ('Lighthouse', 'A synthetic lamp. Needs a sign-in of its own.'),
}
CONFIG = '/api/v1/configs/tool_servers'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--env-file', required=True)
    parser.add_argument('--data', required=True)
    parser.add_argument('--url', required=True)  # The server's: the env file may name an older port.
    parser.add_argument('--origin', required=True)
    parser.add_argument('mode', choices=('on', 'off', 'expire'))
    args = parser.parse_args()

    if args.mode == 'expire':
        with sqlite3.connect(os.path.join(args.data, 'webui.db'), timeout=30) as db:
            changed = db.execute(
                'UPDATE oauth_session SET expires_at = 1 WHERE provider IN (?, ?)',
                [f'mcp:{server}' for server in SERVERS]).rowcount
        print(f'tool sign-ins run out: {changed}')
        return

    env = read_env(args.env_file)
    base = args.url
    token = call(base, 'POST', '/api/v1/auths/signin',
                 {'email': env['OWUI_EMAIL'], 'password': env['OWUI_PASSWORD']})['token']
    connections = [c for c in call(base, 'GET', CONFIG, token=token)['TOOL_SERVER_CONNECTIONS']
                   if (c.get('info') or {}).get('id') not in SERVERS]
    if args.mode == 'on':
        for server, (name, description) in SERVERS.items():
            url = f'{args.origin}/{server}/mcp'
            client = call(base, 'POST', '/api/v1/configs/oauth/clients/register?type=mcp',
                          {'url': url, 'client_id': server, 'auth_type': 'oauth_2.1'}, token=token)
            connections.append({
                'type': 'mcp', 'url': url, 'path': '', 'auth_type': 'oauth_2.1', 'key': '',
                # Everyone on the server may use it, the second user too.
                'config': {'enable': True, 'access_grants': [
                    {'principal_type': 'user', 'principal_id': '*', 'permission': 'read'}]},
                'info': {'id': server, 'name': name, 'description': description,
                         'oauth_client_info': client['oauth_client_info']},
            })
    call(base, 'POST', CONFIG, {'TOOL_SERVER_CONNECTIONS': connections}, token=token)
    listed = {t['id']: t.get('authenticated') for t in call(base, 'GET', '/api/v1/tools/', token=token)}
    shown = {s: listed.get(f'server:mcp:{s}', 'not listed') for s in SERVERS}
    if args.mode == 'on' and 'not listed' in shown.values():
        raise SystemExit(f'tool sign-in: the server does not list them: {shown}')
    print('tool sign-in: ' + ', '.join(f'{SERVERS[s][0]} signed in: {v}' for s, v in shown.items()))


if __name__ == '__main__':
    main()
