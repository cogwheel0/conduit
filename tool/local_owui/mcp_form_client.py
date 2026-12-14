"""Calls the fake model's `book_berth` (fake_mcp_form.py) the way Open
WebUI's MCP client does (open_webui/utils/mcp/client.py): mcp's `Client`
over streamable HTTP, with an elicitation callback. It answers the request
for input with ACTION (an accept sends an invented, valid form) and prints
what it was asked and the tool's result, as JSON.

Usage: <open-webui venv>/bin/python -I mcp_form_client.py URL KIND ACTION
"""

import asyncio
import json
import sys

import httpx2
from mcp import Client
from mcp.client.streamable_http import streamable_http_client
from mcp.types import ElicitResult

ANSWER = {'berth': 'north', 'vessel': 'Kite', 'crew': 3, 'pilot': True, 'services': ['water']}


async def main(url, kind, action):
    asked = []

    async def elicit(context, params):
        asked.append(params.model_dump(
            mode='json', by_alias=True, include={'mode', 'message', 'requested_schema', 'url'}))
        if action == 'accept' and asked[-1].get('mode') != 'url':
            return ElicitResult(action='accept', content=ANSWER)
        return ElicitResult(action=action)

    async with httpx2.AsyncClient(timeout=httpx2.Timeout(30, read=300)) as http:
        async with Client(streamable_http_client(url, http_client=http),
                          read_timeout_seconds=10, elicitation_callback=elicit) as client:
            result = await client.call_tool('book_berth', {'kind': kind})
    print(json.dumps({'asked': asked, 'result': [c.text for c in result.content]}))


if __name__ == '__main__':
    asyncio.run(main(*sys.argv[1:]))
