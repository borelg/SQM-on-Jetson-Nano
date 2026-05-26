import asyncio
import json
import logging
from typing import Set

from fastapi import WebSocket, WebSocketDisconnect

logger = logging.getLogger(__name__)


class ConnectionManager:
    def __init__(self) -> None:
        self._connections: Set[WebSocket] = set()

    async def connect(self, ws: WebSocket) -> None:
        await ws.accept()
        self._connections.add(ws)
        logger.info("WebSocket client connected (total: %d)", len(self._connections))

    def disconnect(self, ws: WebSocket) -> None:
        self._connections.discard(ws)
        logger.info("WebSocket client disconnected (total: %d)", len(self._connections))

    @property
    def has_connections(self) -> bool:
        return len(self._connections) > 0

    async def broadcast(self, data: dict) -> None:
        payload = json.dumps(data)
        dead: Set[WebSocket] = set()
        for ws in self._connections:
            try:
                await ws.send_text(payload)
            except Exception:
                dead.add(ws)
        for ws in dead:
            self._connections.discard(ws)


class StatsBroadcaster:
    def __init__(self) -> None:
        self.manager = ConnectionManager()
        self._task: asyncio.Task = None

    async def websocket_endpoint(self, websocket: WebSocket) -> None:
        await self.manager.connect(websocket)
        try:
            while True:
                await websocket.receive_text()
        except WebSocketDisconnect:
            pass
        finally:
            self.manager.disconnect(websocket)

    async def start(
        self,
        config_mgr,
        sqm_mgr,
        interval_s: int = 2,
    ) -> None:
        async def _loop() -> None:
            while True:
                if self.manager.has_connections:
                    try:
                        config = config_mgr.get()
                        wan_stats = None
                        lan_stats = None

                        if config.wan_interface:
                            try:
                                wan_stats = (await sqm_mgr.get_stats(config.wan_interface)).model_dump()
                            except Exception:
                                pass

                        if config.lan_interface:
                            try:
                                lan_stats = (await sqm_mgr.get_stats(config.lan_interface)).model_dump()
                            except Exception:
                                pass

                        await self.manager.broadcast({
                            "type": "stats",
                            "sqm_enabled": config.sqm_enabled,
                            "wan": wan_stats,
                            "lan": lan_stats,
                        })
                    except Exception as exc:
                        logger.error("Stats broadcast error: %s", exc)

                await asyncio.sleep(interval_s)

        self._task = asyncio.create_task(_loop())
        logger.info("Stats broadcast started (interval=%ds)", interval_s)

    async def stop(self) -> None:
        if self._task is not None:
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
            self._task = None
            logger.info("Stats broadcast stopped")
