import logging
import time
from typing import List

from fastapi import APIRouter, Depends, HTTPException

from .models import (
    ApiResponse,
    HealthResponse,
    InterfaceInfo,
    SQMConfig,
    SQMConfigUpdate,
    SQMStatus,
    QdiscStats,
    ServiceBootStatus,
)
from .sqm import SQMError
from .state import AppState, get_state

logger = logging.getLogger(__name__)

router = APIRouter(prefix="/api")

_start_time: float = time.monotonic()


@router.get("/interfaces", response_model=List[InterfaceInfo])
async def list_interfaces(
    refresh: bool = False,
    state: AppState = Depends(get_state),
):
    try:
        ifaces = await state.sqm_mgr.get_interfaces(force=refresh)
        return ifaces
    except Exception as exc:
        logger.error("Failed to list interfaces: %s", exc)
        raise HTTPException(status_code=500, detail=str(exc))


@router.get("/config", response_model=SQMConfig)
async def get_config(state: AppState = Depends(get_state)):
    return state.config_mgr.get()


@router.put("/config", response_model=ApiResponse)
async def update_config(
    patch: SQMConfigUpdate,
    state: AppState = Depends(get_state),
):
    try:
        state.config_mgr.update(patch)
        return ApiResponse(success=True, message="Configuration saved")
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc))
    except Exception as exc:
        logger.error("Failed to update config: %s", exc)
        raise HTTPException(status_code=500, detail=str(exc))


@router.post("/sqm/apply", response_model=ApiResponse)
async def apply_sqm(state: AppState = Depends(get_state)):
    config = state.config_mgr.get()

    if not config.wan_interface:
        raise HTTPException(status_code=422, detail="WAN interface not configured")
    if not config.lan_interface:
        raise HTTPException(status_code=422, detail="LAN interface not configured")

    try:
        await state.sqm_mgr.apply(
            wan_iface=config.wan_interface,
            lan_iface=config.lan_interface,
            upload_mbit=config.upload_mbit,
            download_mbit=config.download_mbit,
            cake_options=config.cake_options,
        )
        state.config_mgr.set_enabled(True)
        return ApiResponse(
            success=True,
            message=f"SQM applied: WAN={config.wan_interface} ↑{config.upload_mbit}Mbps, LAN={config.lan_interface} ↓{config.download_mbit}Mbps",
        )
    except SQMError as exc:
        logger.error("SQM apply failed: %s", exc)
        raise HTTPException(status_code=500, detail=str(exc))


@router.post("/sqm/remove", response_model=ApiResponse)
async def remove_sqm(state: AppState = Depends(get_state)):
    config = state.config_mgr.get()

    if not config.wan_interface or not config.lan_interface:
        state.config_mgr.set_enabled(False)
        return ApiResponse(success=True, message="SQM not configured, nothing to remove")

    try:
        await state.sqm_mgr.remove(
            wan_iface=config.wan_interface,
            lan_iface=config.lan_interface,
        )
        state.config_mgr.set_enabled(False)
        return ApiResponse(
            success=True,
            message=f"SQM rules removed from {config.wan_interface} and {config.lan_interface}",
        )
    except SQMError as exc:
        logger.error("SQM remove failed: %s", exc)
        state.config_mgr.set_enabled(False)
        raise HTTPException(status_code=500, detail=str(exc))


@router.get("/sqm/status", response_model=SQMStatus)
async def sqm_status(state: AppState = Depends(get_state)):
    config = state.config_mgr.get()
    wan_stats = QdiscStats(interface=config.wan_interface or "N/A")
    lan_stats = QdiscStats(interface=config.lan_interface or "N/A")

    if config.wan_interface:
        try:
            wan_stats = await state.sqm_mgr.get_stats(config.wan_interface)
        except Exception as exc:
            logger.warning("Failed to get WAN stats: %s", exc)

    if config.lan_interface:
        try:
            lan_stats = await state.sqm_mgr.get_stats(config.lan_interface)
        except Exception as exc:
            logger.warning("Failed to get LAN stats: %s", exc)

    return SQMStatus(
        sqm_enabled=config.sqm_enabled,
        wan=wan_stats,
        lan=lan_stats,
    )


@router.get("/health", response_model=HealthResponse)
async def health_check(state: AppState = Depends(get_state)):
    uptime = time.monotonic() - _start_time
    config = state.config_mgr.get()
    return HealthResponse(
        status="ok",
        sqm_active=config.sqm_enabled,
        uptime_s=round(uptime, 1),
        sch_cake_available=state.prereqs.get("cake_ok", False),
        tc_available=state.prereqs.get("tc_ok", False),
    )


@router.get("/service/boot", response_model=ServiceBootStatus)
async def get_boot_status(state: AppState = Depends(get_state)):
    config = state.config_mgr.get()
    return ServiceBootStatus(boot_enabled=config.boot_enabled)


@router.put("/service/boot", response_model=ApiResponse)
async def set_boot_enabled(
    enabled: bool,
    state: AppState = Depends(get_state),
):
    try:
        state.config_mgr.update(SQMConfigUpdate(boot_enabled=enabled))
        msg = "SQM will auto-start on boot" if enabled else "SQM will NOT auto-start on boot"
        return ApiResponse(success=True, message=msg)
    except Exception as exc:
        logger.error("Failed to set boot_enabled: %s", exc)
        raise HTTPException(status_code=500, detail=str(exc))
