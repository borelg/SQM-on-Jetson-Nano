from typing import Literal, Optional
from pydantic import BaseModel, Field, field_validator
import re

IFACE_PATTERN = re.compile(r"^[a-z][a-z0-9_]{0,14}$")


class InterfaceInfo(BaseModel):
    name: str
    is_up: bool = False
    speed_mbps: Optional[int] = None


class SQMConfig(BaseModel):
    schema_version: Literal[1] = 1
    wan_interface: str = ""
    lan_interface: str = ""
    upload_mbit: int = Field(default=50, ge=1, le=10000)
    download_mbit: int = Field(default=100, ge=1, le=10000)
    cake_options: str = "besteffort wash"
    sqm_enabled: bool = False
    cleanup_on_exit: bool = True
    stats_interval_s: int = Field(default=2, ge=1, le=60)
    boot_enabled: bool = False

    @field_validator("wan_interface", "lan_interface")
    @classmethod
    def validate_interface_name(cls, v: str) -> str:
        if v and not IFACE_PATTERN.match(v):
            raise ValueError(
                f"Invalid interface name '{v}': must match {IFACE_PATTERN.pattern}"
            )
        return v

    @field_validator("cake_options")
    @classmethod
    def validate_cake_options(cls, v: str) -> str:
        allowed_tokens = {
            "besteffort",
            "wash",
            "diffserv4",
            "diffserv8",
            "diffserv3",
            "precedence",
            "flows",
            "nat",
            "nohashmask",
            "raw",
            "lan",
            "ethernet",
            "docsis",
            "atl1",
            "dual-srchost",
            "dual-dsthost",
            "triple-isolate",
            "sqman",
            "ack-filter",
            "ack-filter-aggressive",
            "noack-filter",
            "rt",
            "nonaped",
        }
        if v:
            tokens = v.split()
            for token in tokens:
                token_stripped = token.strip()
                if not token_stripped:
                    continue
                if re.match(r"^\d+[kmg]?bit$", token_stripped):
                    continue
                if token_stripped not in allowed_tokens:
                    raise ValueError(
                        f"Unknown CAKE option: '{token_stripped}'. Allowed: {sorted(allowed_tokens)}"
                    )
        return v


class SQMConfigUpdate(BaseModel):
    wan_interface: Optional[str] = None
    lan_interface: Optional[str] = None
    upload_mbit: Optional[int] = Field(default=None, ge=1, le=10000)
    download_mbit: Optional[int] = Field(default=None, ge=1, le=10000)
    cake_options: Optional[str] = None
    cleanup_on_exit: Optional[bool] = None
    stats_interval_s: Optional[int] = Field(default=None, ge=1, le=60)
    boot_enabled: Optional[bool] = None

    @field_validator("wan_interface", "lan_interface")
    @classmethod
    def validate_interface_name(cls, v: Optional[str]) -> Optional[str]:
        if v is not None and v != "" and not IFACE_PATTERN.match(v):
            raise ValueError(
                f"Invalid interface name '{v}': must match {IFACE_PATTERN.pattern}"
            )
        return v


class QdiscStats(BaseModel):
    interface: str
    active: bool = False
    bandwidth: Optional[str] = None
    dropped: int = 0
    overlimit: int = 0
    overlimits: int = 0
    backlog_bytes: int = 0
    backlog_packets: int = 0
    sent_bytes: int = 0
    sent_packets: int = 0
    raw_output: str = ""


class SQMStatus(BaseModel):
    sqm_enabled: bool = False
    wan: QdiscStats
    lan: QdiscStats


class ApiResponse(BaseModel):
    success: bool
    message: str
    data: Optional[dict] = None


class HealthResponse(BaseModel):
    status: str
    sqm_active: bool
    uptime_s: float
    sch_cake_available: bool
    tc_available: bool


class ServiceBootStatus(BaseModel):
    boot_enabled: bool
