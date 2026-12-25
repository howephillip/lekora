"""Doing a change once (docs/protocol.md, "Trying again"): a phone that lost the reply sends the same
request again with the same ``request_id`` and gets the first answer, instead of a second task or a
second cron job. Kept in memory for the newest requests; the app also looks at the list first, so a
Hermes restart in between is covered too."""

from __future__ import annotations

import asyncio
from collections import OrderedDict
from typing import Any, Awaitable, Callable


class Once:
    def __init__(self, limit: int = 200) -> None:
        self._limit = limit
        self._held: "OrderedDict[tuple[str, str], asyncio.Task]" = OrderedDict()

    async def do(self, kind: str, request_id: Any, work: Callable[[], Awaitable[Any]]) -> Any:
        """``work``'s result, or the first one when this request was already done (or is being done).
        A refusal isn't remembered, so it can be tried again. No id (an older app): just done."""
        if not isinstance(request_id, str) or not 8 <= len(request_id) <= 100:
            return await work()
        key = (kind, request_id)
        task = self._held.get(key)
        if task is None:
            task = asyncio.ensure_future(work())
            self._held[key] = task
            while len(self._held) > self._limit:
                self._held.popitem(last=False)
        try:
            return await asyncio.shield(task)  # one phone leaving doesn't stop it for the next try
        except BaseException:
            if task.done() and self._held.get(key) is task:
                del self._held[key]
            raise
