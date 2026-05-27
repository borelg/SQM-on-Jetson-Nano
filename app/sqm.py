import asyncio
import logging
import os
import re
import shutil
from pathlib import Path
from typing import List, Optional, Tuple

from .models import InterfaceInfo, QdiscStats

logger = logging.getLogger(__name__)

SQM_CTL_PATH = os.environ.get(
    "SQM_CTL_PATH", "/opt/sqm/sqm_ctl.sh"
)
TC_BINARY = os.environ.get("TC_BINARY", shutil.which("tc") or "/usr/sbin/tc")
MODPROBE_BINARY = os.environ.get(
    "MODPROBE_BINARY", shutil.which("modprobe") or "/sbin/modprobe"
)
ETHTOOL_BINARY = os.environ.get(
    "ETHTOOL_BINARY", shutil.which("ethtool") or "/usr/sbin/ethtool"
)
SYS_NET = Path(os.environ.get("SYS_NET_PATH", "/sys/class/net"))

IFACE_PATTERN = re.compile(r"^[a-z][a-z0-9_]{0,29}$")
BANDWIDTH_PATTERN = re.compile(r"^\d+$")


class SQMError(Exception):
    pass


class SQMManager:
    def __init__(self) -> None:
        self._lock = asyncio.Lock()
        self._interface_cache: Optional[List[InterfaceInfo]] = None
        self._cake_loaded = False

    async def _run(
        self,
        args: List[str],
        timeout: float = 10.0,
    ) -> Tuple[int, str, str]:
        logger.debug("Running command: %s", " ".join(args))
        try:
            proc = await asyncio.create_subprocess_exec(
                *args,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
            )
            stdout, stderr = await asyncio.wait_for(
                proc.communicate(), timeout=timeout
            )
            out = stdout.decode("utf-8", errors="replace").strip()
            err = stderr.decode("utf-8", errors="replace").strip()
            logger.debug(
                "Command exit=%d stdout=%r stderr=%r", proc.returncode, out[:200], err[:200]
            )
            return proc.returncode or 0, out, err
        except asyncio.TimeoutError:
            proc.kill()
            raise SQMError(f"Command timed out after {timeout}s: {' '.join(args)}")
        except FileNotFoundError:
            raise SQMError(f"Command not found: {args[0]}")
        except Exception as exc:
            raise SQMError(f"Command execution failed: {exc}")

    def _validate_iface(self, iface: str) -> None:
        if not IFACE_PATTERN.match(iface):
            raise SQMError(f"Invalid interface name: {iface!r}")

    def _validate_bandwidth(self, bw: int) -> None:
        if not (1 <= bw <= 10000):
            raise SQMError(f"Bandwidth out of range (1-10000): {bw}")

    def _use_helper(self) -> bool:
        return Path(SQM_CTL_PATH).is_file() and os.access(SQM_CTL_PATH, os.X_OK)

    async def check_prerequisites(self) -> Tuple[bool, bool]:
        tc_ok = Path(TC_BINARY).is_file() and os.access(TC_BINARY, os.X_OK)
        cake_ok = False
        if tc_ok:
            rc, out, _ = await self._run([TC_BINARY, "qdisc", "list"], timeout=5.0)
            if rc == 0 and "cake" in out:
                cake_ok = True
            else:
                rc2, _, _ = await self._run(
                    [MODPROBE_BINARY, "sch_cake"], timeout=5.0
                )
                if rc2 == 0:
                    cake_ok = True
                    self._cake_loaded = True
                    logger.info("sch_cake kernel module loaded")
        return cake_ok, tc_ok

    async def get_interfaces(self, force: bool = False) -> List[InterfaceInfo]:
        if not force and self._interface_cache is not None:
            return self._interface_cache

        interfaces: List[InterfaceInfo] = []

        if not SYS_NET.exists():
            logger.warning("%s not found, cannot enumerate interfaces", SYS_NET)
            return interfaces

        for entry in sorted(SYS_NET.iterdir()):
            name = entry.name
            if name == "lo" or name.startswith("ifb"):
                continue

            is_up = False
            operstate_path = entry / "operstate"
            if operstate_path.exists():
                try:
                    state = operstate_path.read_text().strip()
                    is_up = state == "up"
                except Exception:
                    pass

            speed: Optional[int] = None
            if is_up and Path(ETHTOOL_BINARY).is_file():
                try:
                    proc = await asyncio.create_subprocess_exec(
                        ETHTOOL_BINARY, name,
                        stdout=asyncio.subprocess.PIPE,
                        stderr=asyncio.subprocess.PIPE,
                    )
                    stdout, _ = await asyncio.wait_for(proc.communicate(), timeout=3.0)
                    out = stdout.decode("utf-8", errors="replace")
                    match = re.search(r"Speed:\s*(\d+)\s*Mb/s", out)
                    if match:
                        speed = int(match.group(1))
                except Exception:
                    pass

            interfaces.append(InterfaceInfo(name=name, is_up=is_up, speed_mbps=speed))

        self._interface_cache = interfaces
        logger.debug("Detected %d physical interfaces", len(interfaces))
        return interfaces

    async def apply(
        self,
        wan_iface: str,
        lan_iface: str,
        upload_mbit: int,
        download_mbit: int,
        cake_options: str = "besteffort wash",
    ) -> None:
        async with self._lock:
            self._validate_iface(wan_iface)
            self._validate_iface(lan_iface)
            self._validate_bandwidth(upload_mbit)
            self._validate_bandwidth(download_mbit)

            if wan_iface == lan_iface:
                raise SQMError("WAN and LAN interfaces must be different")

            if not self._cake_loaded:
                rc, _, err = await self._run(
                    [MODPROBE_BINARY, "sch_cake"], timeout=5.0
                )
                if rc != 0:
                    raise SQMError(f"Failed to load sch_cake: {err}")
                self._cake_loaded = True

            await self._disable_offloading(wan_iface)
            await self._disable_offloading(lan_iface)

            if self._use_helper():
                await self._apply_via_helper(
                    wan_iface, lan_iface, upload_mbit, download_mbit
                )
            else:
                await self._apply_direct(
                    wan_iface, lan_iface, upload_mbit, download_mbit, cake_options
                )

    async def _disable_offloading(self, iface: str) -> None:
        if not Path(ETHTOOL_BINARY).is_file():
            return
        for args in [
            [ETHTOOL_BINARY, "-K", iface, "tso", "off", "gso", "off", "gro", "off"],
            [ETHTOOL_BINARY, "-K", iface, "rx", "off", "tx", "off"],
            [ETHTOOL_BINARY, "--set-ring", iface, "rx", "512", "tx", "512"],
        ]:
            try:
                await self._run(args, timeout=5.0)
            except Exception:
                pass

    async def _apply_via_helper(
        self,
        wan_iface: str,
        lan_iface: str,
        upload_mbit: int,
        download_mbit: int,
    ) -> None:
        rc, out, err = await self._run(
            [
                SQM_CTL_PATH,
                "apply",
                wan_iface,
                lan_iface,
                str(upload_mbit),
                str(download_mbit),
            ],
            timeout=15.0,
        )
        if rc != 0:
            raise SQMError(f"sqm_ctl.sh apply failed (rc={rc}): {err or out}")

    async def _apply_direct(
        self,
        wan_iface: str,
        lan_iface: str,
        upload_mbit: int,
        download_mbit: int,
        cake_options: str,
    ) -> None:
        rc, _, err = await self._run(
            [
                TC_BINARY, "qdisc", "replace", "dev", wan_iface,
                "root", "cake", "bandwidth", f"{upload_mbit}mbit",
            ] + cake_options.split(),
            timeout=10.0,
        )
        if rc != 0:
            raise SQMError(f"Failed to apply upload rule on {wan_iface}: {err}")

        rc, _, err = await self._run(
            [
                TC_BINARY, "qdisc", "replace", "dev", lan_iface,
                "root", "cake", "bandwidth", f"{download_mbit}mbit",
            ] + cake_options.split(),
            timeout=10.0,
        )
        if rc != 0:
            logger.error("Upload rule applied but download rule failed on %s: %s", lan_iface, err)
            try:
                await self._run(
                    [TC_BINARY, "qdisc", "del", "dev", wan_iface, "root"],
                    timeout=5.0,
                )
            except Exception:
                pass
            raise SQMError(f"Failed to apply download rule on {lan_iface}: {err}")

        logger.info(
            "SQM applied: WAN=%s upload=%dmbit, LAN=%s download=%dmbit, options=%s",
            wan_iface, upload_mbit, lan_iface, download_mbit, cake_options,
        )

    async def remove(self, wan_iface: str, lan_iface: str) -> None:
        async with self._lock:
            self._validate_iface(wan_iface)
            self._validate_iface(lan_iface)

            if self._use_helper():
                await self._remove_via_helper(wan_iface, lan_iface)
            else:
                await self._remove_direct(wan_iface, lan_iface)

    async def _remove_via_helper(
        self, wan_iface: str, lan_iface: str
    ) -> None:
        rc, out, err = await self._run(
            [SQM_CTL_PATH, "remove", wan_iface, lan_iface],
            timeout=10.0,
        )
        if rc != 0:
            raise SQMError(f"sqm_ctl.sh remove failed (rc={rc}): {err or out}")

    async def _remove_direct(
        self, wan_iface: str, lan_iface: str
    ) -> None:
        errors: List[str] = []

        rc, _, err = await self._run(
            [TC_BINARY, "qdisc", "del", "dev", wan_iface, "root"],
            timeout=5.0,
        )
        if rc != 0 and "Cannot find" not in err and "No such file" not in err:
            errors.append(f"WAN ({wan_iface}): {err}")

        rc, _, err = await self._run(
            [TC_BINARY, "qdisc", "del", "dev", lan_iface, "root"],
            timeout=5.0,
        )
        if rc != 0 and "Cannot find" not in err and "No such file" not in err:
            errors.append(f"LAN ({lan_iface}): {err}")

        if errors:
            raise SQMError("Errors removing rules: " + "; ".join(errors))

        logger.info("SQM rules removed from WAN=%s LAN=%s", wan_iface, lan_iface)

    async def get_stats(self, iface: str) -> QdiscStats:
        self._validate_iface(iface)
        empty = QdiscStats(interface=iface)

        if self._use_helper():
            rc, out, err = await self._run(
                [SQM_CTL_PATH, "stats", iface], timeout=5.0
            )
            if rc != 0:
                return empty
            return self._parse_tc_stats(iface, out)

        rc, out, err = await self._run(
            [TC_BINARY, "-s", "qdisc", "show", "dev", iface], timeout=5.0
        )
        if rc != 0:
            return empty

        return self._parse_tc_stats(iface, out)

    def _parse_tc_stats(self, iface: str, raw: str) -> QdiscStats:
        stats = QdiscStats(interface=iface, raw_output=raw)

        if "cake" not in raw:
            stats.active = False
            return stats

        stats.active = True

        bw_match = re.search(r"bandwidth\s+(\S+)", raw)
        if bw_match:
            stats.bandwidth = bw_match.group(1)

        sent_match = re.search(r"Sent\s+(\d+)\s+bytes\s+(\d+)\s+pkt", raw)
        if sent_match:
            stats.sent_bytes = int(sent_match.group(1))
            stats.sent_packets = int(sent_match.group(2))

        dropped_match = re.search(r"dropped\s+(\d+)", raw)
        if dropped_match:
            stats.dropped = int(dropped_match.group(1))

        overlimit_match = re.search(r"overlimits\s+(\d+)", raw)
        if overlimit_match:
            stats.overlimits = int(overlimit_match.group(1))

        backlog_match = re.search(
            r"backlog\s+(\d+)b\s+(\d+)p", raw
        )
        if backlog_match:
            stats.backlog_bytes = int(backlog_match.group(1))
            stats.backlog_packets = int(backlog_match.group(2))

        return stats

    def invalidate_cache(self) -> None:
        self._interface_cache = None
