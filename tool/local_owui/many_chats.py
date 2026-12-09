"""Add a chat list the size of a long-used account to the seeded admin, for
measuring the native chat list against the Flutter sidebar.

Usage (owui.sh many-chats runs it, once per seed):
  python3 -I many_chats.py --env-file FILE --data DIR

On top of what seed.py made:

- 30 folders in three levels (6 top-level, 2 under each, 1 under each of
  those), three of them open: the first top-level folder, its first
  subfolder, and the second top-level folder;
- 1,000 chats in the list, every seventh filed in a folder in turn and 20
  pinned, plus 200 archived ones, each with a short exchange, their dates
  spread over two years by writing `updated_at` in the server's SQLite file.

Reads the admin from the env file seed.py wrote. owui.sh refuses a second
run after one that stopped part way (`owui.sh reset` starts over). Ends by
reading the server's SQLite file back and stops with an error when the
counts are not what it made. Every title and text is invented. Prints only
counts.
"""

import argparse
import json
import os
import sqlite3
import time
import urllib.error
import urllib.request
import uuid

MODEL = 'fake-model'
LISTED = 1000
PINNED = 20
ARCHIVED = 200
FILED_EVERY = 7

# 40 x 30 invented titles, every one different.
FIRST = [
    'Amber', 'Basalt', 'Cedar', 'Dune', 'Ember', 'Fern', 'Granite', 'Harbor',
    'Indigo', 'Juniper', 'Kelp', 'Lichen', 'Meadow', 'Nettle', 'Orchard',
    'Pebble', 'Quartz', 'Reed', 'Saffron', 'Thistle', 'Umber', 'Willow',
    'Yarrow', 'Zinnia', 'Alder', 'Bramble', 'Clover', 'Driftwood', 'Estuary',
    'Flint', 'Gorse', 'Heather', 'Iris', 'Jasper', 'Kestrel', 'Larch',
    'Marram', 'Nutmeg', 'Oxbow', 'Pinecone',
]
SECOND = [
    'budget', 'checklist', 'sketch', 'timeline', 'recipe', 'route',
    'reading notes', 'packing list', 'repair log', 'shopping list', 'plan',
    'questions', 'draft', 'outline', 'schedule', 'glossary', 'puzzle',
    'workout', 'tasting notes', 'map notes', 'seed list', 'pattern',
    'estimate', 'riddle', 'warm-up', 'inventory', 'itinerary', 'quiz',
    'diagram', 'summary',
]
FOLDER_TOP = ['Allotment', 'Boatyard', 'Choir', 'Darkroom', 'Errands', 'Field trips']
FOLDER_MID = ['Notes', 'Plans']
FOLDER_LEAF = 'Archive box'


class Server:
    """The few calls this makes (as seed.py's, which `-I` keeps from being
    imported)."""

    def __init__(self, base):
        self.base = base.rstrip('/')

    def ok(self, method, path, body=None, token=None):
        req = urllib.request.Request(self.base + path, method=method)
        req.add_header('Content-Type', 'application/json')
        req.add_header('User-Agent', 'conduit-local-owui-many-chats')
        if token:
            req.add_header('Authorization', f'Bearer {token}')
        data = json.dumps(body).encode() if body is not None else None
        try:
            with urllib.request.urlopen(req, data, timeout=60) as resp:
                raw = resp.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as err:
            raise SystemExit(f'{method} {path} -> {err.code}: {err.read()[:300]!r}')


def read_env(path):
    values = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith('#') and '=' in line:
                k, v = line.split('=', 1)
                values[k] = v
    return values


def exchange(title, at):
    """A saved chat with one question and its answer."""
    u, a = str(uuid.uuid4()), str(uuid.uuid4())
    messages = {
        u: {'id': u, 'parentId': None, 'childrenIds': [a], 'role': 'user',
            'content': f'Help me with the {title.lower()}.', 'timestamp': at, 'models': [MODEL]},
        a: {'id': a, 'parentId': u, 'childrenIds': [], 'role': 'assistant',
            'content': 'Start with the part that is due first.', 'model': MODEL,
            'modelName': MODEL, 'done': True, 'timestamp': at + 1},
    }
    return {'chat': {
        'title': title,
        'models': [MODEL],
        'messages': list(messages.values()),
        'history': {'messages': messages, 'currentId': a},
        'timestamp': at * 1000,
    }}


def main():
    parser = argparse.ArgumentParser(description='Add 1,200 synthetic chats and 30 folders.')
    parser.add_argument('--env-file', required=True)
    parser.add_argument('--data', required=True)
    args = parser.parse_args()
    env = read_env(args.env_file)
    server = Server(env['OWUI_URL'])
    token = server.ok('POST', '/api/v1/auths/signin',
                      {'email': env['OWUI_EMAIL'], 'password': env['OWUI_PASSWORD']})['token']

    def folder(name, parent=None):
        return server.ok('POST', '/api/v1/folders/', {'name': name, 'parent_id': parent}, token)['id']

    tops = [folder(name) for name in FOLDER_TOP]
    mids = [folder(name, top) for top in tops for name in FOLDER_MID]
    leaves = [folder(FOLDER_LEAF, mid) for mid in mids]
    folders = tops + mids + leaves
    opened = [tops[0], mids[0], tops[1]]
    for fid in opened:
        server.ok('POST', f'/api/v1/folders/{fid}/update/expanded', {'is_expanded': True}, token)
    print('folders', len(folders), 'open', len(opened))

    now = int(time.time())
    titles = [f'{a} {b}' for a in FIRST for b in SECOND]
    chats = []
    for title in titles[:LISTED + ARCHIVED]:
        chats.append(server.ok('POST', '/api/v1/chats/new', exchange(title, now), token)['id'])
        if len(chats) % 200 == 0:
            print('chats', len(chats))
    listed, archived = chats[:LISTED], chats[LISTED:]

    filed = {}
    for n, cid in enumerate(listed[::FILED_EVERY]):
        fid = folders[n % len(folders)]
        server.ok('POST', f'/api/v1/chats/{cid}/folder', {'folder_id': fid}, token)
        filed[cid] = fid
    pinned = [cid for cid in listed[3::FILED_EVERY] if cid not in filed][:PINNED]
    for cid in pinned:
        server.ok('POST', f'/api/v1/chats/{cid}/pin', None, token)
    for cid in archived:
        server.ok('POST', f'/api/v1/chats/{cid}/archive', None, token)
    print('listed', len(listed), 'filed', len(filed), 'pinned', len(pinned), 'archived', len(archived))

    # Spread over two years, newest first in the order they were made, so
    # the list pages through all of it. Open WebUI has no API for a chat's
    # dates.
    db = sqlite3.connect(os.path.join(args.data, 'webui.db'))
    try:
        span = 2 * 365 * 24 * 3600
        for i, cid in enumerate(chats):
            at = now - 600 - i * span // len(chats)
            db.execute('UPDATE chat SET updated_at = ?, created_at = ? WHERE id = ?', (at, at, cid))
        db.commit()

        def count(sql, ids):
            marks = ','.join('?' * len(ids))
            return db.execute(sql.format(marks), ids).fetchone()[0]

        found = {
            'chats': count('SELECT COUNT(*) FROM chat WHERE id IN ({})', chats),
            'archived': count('SELECT COUNT(*) FROM chat WHERE archived = 1 AND id IN ({})', chats),
            'pinned': count('SELECT COUNT(*) FROM chat WHERE pinned = 1 AND id IN ({})', chats),
            'filed': count('SELECT COUNT(*) FROM chat WHERE folder_id IS NOT NULL AND id IN ({})', chats),
            'folders': count('SELECT COUNT(*) FROM folder WHERE id IN ({})', folders),
            'open': count('SELECT COUNT(*) FROM folder WHERE is_expanded = 1 AND id IN ({})', folders),
        }
    finally:
        db.close()
    made = {'chats': len(chats), 'archived': len(archived), 'pinned': len(pinned),
            'filed': len(filed), 'folders': len(folders), 'open': len(opened)}
    if found != made:
        raise SystemExit(f'the server holds {found}, not {made}')
    print('checked', ' '.join(f'{k} {v}' for k, v in made.items()))


if __name__ == '__main__':
    main()
