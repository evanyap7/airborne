"""After a wake the Mac app pings the brain's WebSocket and reconnects when no
answer comes in 5 s (app/Sources/FreefallClient/BrainConnection.swift
`check`). The brain answers a ping during a session, with no event of its own:
the wire protocol is unchanged."""

import asyncio

from test_server import client


def test_the_brain_answers_a_ping_in_a_session():
    async def main():
        async with client() as (ws, s):
            pong = await ws.ping()
            async with asyncio.timeout(2):
                await pong

    asyncio.run(main())
