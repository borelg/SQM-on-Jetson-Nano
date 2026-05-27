import logging
import os
import signal
import sys
from pathlib import Path

import uvicorn
from fastapi import FastAPI, WebSocket
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import HTMLResponse
from fastapi.staticfiles import StaticFiles

from .config import ConfigManager
from .sqm import SQMManager
from .routes import router
from .ws import StatsBroadcaster
from .state import AppState

logger = logging.getLogger(__name__)

_DEFAULT_CONFIG_DIR = "/app/data" if Path("/.dockerenv").exists() else "."
CONFIG_DIR = os.environ.get("SQM_CONFIG_DIR", _DEFAULT_CONFIG_DIR)

_static_dir = Path(__file__).parent.parent / "static"
_html_path = _static_dir / "index.html"


def setup_logging() -> None:
    root_logger = logging.getLogger()
    root_logger.setLevel(logging.INFO)
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(
        logging.Formatter(
            '{"ts":"%(asctime)s","level":"%(levelname)s",'
            '"logger":"%(name)s","msg":"%(message)s"}'
        )
    )
    root_logger.addHandler(handler)
    for noisy in ("uvicorn.access", "uvicorn.error"):
        logging.getLogger(noisy).setLevel(logging.WARNING)


def create_app() -> FastAPI:
    setup_logging()

    config_mgr = ConfigManager(config_dir=CONFIG_DIR)
    sqm_mgr = SQMManager()
    broadcaster = StatsBroadcaster()
    prereqs = {"cake_ok": False, "tc_ok": False}

    app = FastAPI(
        title="SQM Dashboard",
        version="0.1.0",
        docs_url="/docs",
        redoc_url=None,
    )

    app.state.sqm = AppState(config_mgr, sqm_mgr, prereqs)

    allowed_origins = os.environ.get(
        "SQM_CORS_ORIGINS",
        "http://127.0.0.1:8000,http://localhost:8000,"
        "http://192.168.1.32:8000,http://192.168.2.1:8000",
    )
    origins = [o.strip() for o in allowed_origins.split(",") if o.strip()]

    app.add_middleware(
        CORSMiddleware,
        allow_origins=origins,
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    app.include_router(router)

    @app.websocket("/ws/stats")
    async def ws_stats(websocket: WebSocket):
        await broadcaster.websocket_endpoint(websocket)

    if _html_path.exists():

        @app.get("/", response_class=HTMLResponse)
        async def serve_index():
            return _html_path.read_text(encoding="utf-8")

        if _static_dir.exists():
            app.mount("/static", StaticFiles(directory=str(_static_dir)), name="static")

    @app.on_event("startup")
    async def on_startup():
        logger.info("SQM Dashboard starting up")
        try:
            cake_ok, tc_ok = await sqm_mgr.check_prerequisites()
            prereqs["cake_ok"] = cake_ok
            prereqs["tc_ok"] = tc_ok
            logger.info("Prerequisites: sch_cake=%s, tc=%s", cake_ok, tc_ok)
        except Exception as exc:
            logger.error("Prerequisite check failed: %s", exc)

        config = config_mgr.get()
        await broadcaster.start(config_mgr, sqm_mgr, interval_s=config.stats_interval_s)

        if config.boot_enabled and config.wan_interface and config.lan_interface:
            logger.info("boot_enabled=true: auto-applying saved SQM configuration on startup")
            try:
                await sqm_mgr.apply(
                    wan_iface=config.wan_interface,
                    lan_iface=config.lan_interface,
                    upload_mbit=config.upload_mbit,
                    download_mbit=config.download_mbit,
                    cake_options=config.cake_options,
                )
                config_mgr.set_enabled(True)
                logger.info("SQM auto-applied successfully on startup")
            except Exception as exc:
                logger.error("SQM auto-apply on startup failed: %s", exc)
                config_mgr.set_enabled(False)

    @app.on_event("shutdown")
    async def on_shutdown():
        logger.info("SQM Dashboard shutting down")
        await broadcaster.stop()

        config = config_mgr.get()
        if config.cleanup_on_exit and config.sqm_enabled:
            if config.wan_interface and config.lan_interface:
                logger.info("Cleanup on exit: removing SQM rules")
                try:
                    await sqm_mgr.remove(
                        wan_iface=config.wan_interface,
                        lan_iface=config.lan_interface,
                    )
                except Exception as exc:
                    logger.error("Cleanup failed: %s", exc)
                config_mgr.set_enabled(False)

    def _signal_handler(sig, frame):
        logger.info("Received signal %s, initiating graceful shutdown", sig)
        raise SystemExit(0)

    signal.signal(signal.SIGTERM, _signal_handler)
    signal.signal(signal.SIGINT, _signal_handler)

    return app


app = create_app()


def main() -> None:
    host = os.environ.get("SQM_HOST", "0.0.0.0")
    port = int(os.environ.get("SQM_PORT", "8000"))
    log_level = os.environ.get("SQM_LOG_LEVEL", "info").lower()

    uvicorn.run(
        "app.main:app",
        host=host,
        port=port,
        log_level=log_level,
        access_log=False,
    )


if __name__ == "__main__":
    main()
