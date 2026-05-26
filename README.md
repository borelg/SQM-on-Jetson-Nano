<p align="center">
  <img src="https://img.shields.io/badge/platform-Jetson_Nano_B01-76B900?style=flat-square&logo=nvidia" alt="Platform">
  <img src="https://img.shields.io/badge/python-3.8%2B-3776AB?style=flat-square&logo=python&logoColor=white" alt="Python">
  <img src="https://img.shields.io/badge/FastAPI-0.100%2B-009688?style=flat-square&logo=fastapi&logoColor=white" alt="FastAPI">
  <img src="https://img.shields.io/badge/qdisc-CAKE-orange?style=flat-square" alt="CAKE">
  <img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="License">
</p>

<h1 align="center">SQM Dashboard for Jetson Nano</h1>

<p align="center">
  Web dashboard to manage <strong>CAKE Smart Queue Management</strong> on an NVIDIA Jetson Nano,<br>
  eliminating <strong>Bufferbloat</strong> in 5G FWA home networks with a single click.
</p>

---

## Table of Contents

- [What It Solves](#what-it-solves)
- [Network Architecture](#network-architecture)
- [Features](#features)
- [Project Structure](#project-structure)
- [Quick Start](#quick-start)
- [Installation](#installation)
  - [Option A: Docker (Recommended)](#option-a-docker-recommended)
  - [Option B: Bare Metal](#option-b-bare-metal)
- [Network Setup Script](#network-setup-script)
- [Building the CAKE Kernel Module](#building-the-cake-kernel-module)
- [Usage](#usage)
- [API Reference](#api-reference)
- [Security Architecture](#security-architecture)
- [Configuration](#configuration)
- [Troubleshooting](#troubleshooting)
- [Hardware Requirements](#hardware-requirements)
- [How It Works](#how-it-works)
- [License](#license)

---

## What It Solves

5G FWA connections suffer from **Bufferbloat** — excessive latency under load caused by large internal buffers in the modem and multipath interference on 5G radio bands. Typical symptoms:

| Metric | Without SQM | With SQM (CAKE) |
|---|---|---|
| Upload latency under load | +600 ms | +5 ms |
| Download latency under load | +100 ms | +3 ms |
| Video call quality | Freezes, drops | Smooth, stable |
| Gaming latency | Unplayable | Responsive |

The TP-Link Archer NX200 (and most 5G CPEs) lack any SQM capability. This project places a Jetson Nano **in-line** between the modem and the LAN, running the Linux kernel's `sch_cake` qdisc to actively shape traffic and eliminate Bufferbloat.

---

## Network Architecture

```
[Internet] ──5G── [TP-Link NX200] ──eth── [Jetson Nano] ──USB-LAN── [Switch] ── [AX3000 AP]
                     192.168.1.1                │                            │
                              WAN: eth0         │                     LAN: eth1
                           192.168.1.32         │                   192.168.2.1
                                    CAKE ↑ egress │              CAKE ↓ egress
                                      (upload)    │              (download)
                                                  ▼
                                          [Home devices]
                                          192.168.2.x/24
```

**Key design decisions:**

- **Two physical NICs, no IFB** — Upload shaping on WAN egress, download shaping on LAN egress. No virtual `ifb0` redirect needed.
- **Double NAT** — NX200 (edge) + Jetson (inner). Negligible overhead; avoids need for static routes on the NX200 (which it doesn't support).
- **Jetson as DHCP/DNS** — `dnsmasq` on the LAN interface gives central control over all home devices.
- **Router mode** (not bridge) — CAKE works natively on router egress; per-flow fairness works correctly.

> Full step-by-step network configuration: [Configuration Guide](Configuration_guide.md)

---

## Features

- **One-click SQM** — Apply or remove CAKE traffic shaping rules with a single button
- **Real-time stats** — WebSocket-pushed packet metrics (drops, overlimits, backlog) with live charts
- **Parsed metrics + raw fallback** — Clean status cards for quick glance; collapsible raw `tc` output for debugging
- **Dark/Light theme** — Persistent theme toggle, dark by default
- **Interface auto-detection** — Scans `/sys/class/net/` with speed/state info from `ethtool`
- **Config persistence** — Validated JSON with schema versioning, backup/recovery on corruption
- **Least-privilege design** — App runs as normal user; only `sqm_ctl.sh` holds `CAP_NET_ADMIN`
- **Input validation** — Pydantic validates interface names, bandwidth ranges, and CAKE option tokens
- **Docker-ready** — Built-in Dockerfile + compose with `network_mode: host` + `CAP_NET_ADMIN`
- **Graceful shutdown** — Optional rule cleanup on exit, saves config before stopping
- **Auto-apply on boot** — Re-applies saved SQM config after reboot
- **Health endpoint** — `/api/health` for monitoring sch_cake and tc availability
- **Network setup script** — Interactive CLI to configure IP forwarding, NAT, dnsmasq, firewall
- **Full rollback** — One-command undo of all network changes with timestamped backups

---

## Project Structure

```
sqm-dashboard/
├── app/                          # Python backend (FastAPI)
│   ├── __init__.py               # Package exports
│   ├── main.py                   # App factory, lifecycle, CORS, signal handlers
│   ├── models.py                 # Pydantic v2 models with field validators
│   ├── config.py                 # JSON config persistence with backup/recovery
│   ├── sqm.py                    # Async SQM command executor (tc, modprobe)
│   ├── routes.py                 # REST API endpoints (7 routes)
│   ├── ws.py                     # WebSocket stats broadcaster (2s push)
│   └── state.py                  # FastAPI app.state + Depends injection
├── static/
│   └── index.html                # Frontend SPA (Tailwind + Chart.js + WebSocket)
├── sqm_ctl.sh                    # Privileged helper script (CAP_NET_ADMIN only)
├── build_cake.sh                 # Builds sch_cake kernel module for Jetson (4.9.x-tegra)
├── sqm_network_setup.sh          # Interactive network configuration script
├── Dockerfile                    # Python 3.8-slim + iproute2 + kmod + ethtool
├── docker-compose.yml            # Host network + NET_ADMIN + module mount
├── requirements.txt              # fastapi + uvicorn + pydantic
├── sqm-dashboard.service         # systemd unit for bare-metal deployment
└── Configuration_guide.md        # Full network setup walkthrough
```

---

## Quick Start

The fastest path to a working SQM router on your Jetson Nano:

```bash
# 1. Clone the repo
git clone https://github.com/YOUR_USERNAME/sqm-dashboard.git
cd sqm-dashboard

# 2. Build and install the CAKE kernel module
sudo ./build_cake.sh

# 3. Configure the Jetson as a router (interactive)
sudo ./sqm_network_setup.sh setup

# 4. Start the dashboard
docker compose up -d

# 5. Open in browser
# http://192.168.2.1:8000
```

---

## Installation

### Option A: Docker (Recommended)

Docker avoids any system Python changes on the Jetson. The container has its own Python 3.8 runtime and all dependencies.

**Prerequisites:**

```bash
sudo apt-get install -y docker.io docker-compose
sudo usermod -aG docker $USER
# Log out and back in for group change
```

**Build and run:**

```bash
docker compose up -d
```

The dashboard starts at `http://<jetson-ip>:8000`.

**What the container needs:**

| Docker Setting | Value | Why |
|---|---|---|
| `network_mode: host` | Required | Container must see/manage host network interfaces |
| `cap_add: NET_ADMIN` | Required | `tc` commands need `CAP_NET_ADMIN` |
| `/lib/modules:ro` mount | Required | Container must load `sch_cake` kernel module |
| `/sys/class/net:ro` mount | Required | Interface detection without `ls /sys/class/net/` |

**Logs:**

```bash
docker compose logs -f
```

**Stop:**

```bash
docker compose down
```

### Option B: Bare Metal

For the Jetson Nano's native deployment without Docker:

```bash
# Install Python 3.8 (Jetson's default is 3.6 — too old)
sudo add-apt-repository -y ppa:deadsnakes/ppa
sudo apt-get update
sudo apt-get install -y python3.8 python3.8-venv python3.8-dev

# Create and activate venv
python3.8 -m venv venv
source venv/bin/pip install --upgrade pip
./venv/bin/pip install -r requirements.txt

# Run
./venv/bin/python -m uvicorn app.main:app --host 0.0.0.0 --port 8000
```

**systemd auto-start:**

```bash
# Edit the .service file to match your paths and username
sudo cp sqm-dashboard.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now sqm-dashboard
```

---

## Network Setup Script

The `sqm_network_setup.sh` script handles all Linux-level network configuration to turn the Jetson into an SQM router. It's fully interactive with backups and rollback.

### What it configures

| Component | What it does |
|---|---|
| `/etc/network/interfaces` | Sets WAN (static) and LAN (static) IP configuration |
| IP forwarding | `sysctl net.ipv4.ip_forward=1` (persistent) |
| NAT masquerade | `iptables POSTROUTING MASQUERADE` on WAN interface |
| Forwarding rules | `iptables FORWARD ACCEPT` LAN→WAN and return |
| Firewall | Block WAN input, allow LAN SSH/HTTP/DHCP/DNS/ICMP |
| dnsmasq | DHCP server + DNS forwarder on LAN interface |
| `/etc/resolv.conf` | Points to local dnsmasq with public DNS fallback |
| sch_cake check | Verifies or offers to build the kernel module |

### Usage

```bash
sudo ./sqm_network_setup.sh            # Interactive menu
sudo ./sqm_network_setup.sh setup      # Run setup directly
sudo ./sqm_network_setup.sh rollback   # Undo all changes
sudo ./sqm_network_setup.sh status     # Show network status + test connectivity
```

### How rollback works

- Every modified file is backed up to `.sqm_setup_backups/` with timestamps
- A state file (`.sqm_network_state`) records interface names and IPs
- Rollback restores all config files, stops dnsmasq, flushes iptables, disables IP forwarding
- Optionally re-enables NetworkManager

---

## Building the CAKE Kernel Module

The Jetson Nano's L4T kernel (4.9.253-tegra) does not include `sch_cake`. The `build_cake.sh` script compiles it as an out-of-tree module.

### What it does

1. Locates kernel headers (tries `nvidia-l4t-kernel-headers`, then full source, then NVIDIA archive)
2. Clones the upstream `sch_cake` source from [github.com/dtaht/sch_cake](https://github.com/dtaht/sch_cake)
3. Compiles `sch_cake.ko` against the running kernel
4. Installs to `/lib/modules/$(uname -r)/extra/`
5. Runs `depmod` and `modprobe sch_cake`
6. Creates `/etc/modules-load.d/sch_cake.conf` for auto-load on boot

### Usage

```bash
sudo ./build_cake.sh
```

### Verify

```bash
lsmod | grep sch_cake
tc qdisc list | grep cake
```

---

## Usage

### Dashboard

1. Open `http://<jetson-lan-ip>:8000` from any device on the LAN
2. Select your **WAN interface** (connected to modem, e.g., `eth0`)
3. Select your **LAN interface** (connected to switch, e.g., `eth1`)
4. Set **Upload** and **Download** bandwidth limits (see tuning below)
5. Click **Save Config**, then **Apply SQM**
6. Monitor real-time stats in the status cards and charts

### Bandwidth Tuning (Critical)

CAKE only works if the bandwidth limit is set **below** the actual link speed. If you set it too high, the modem's buffers still fill up and Bufferbloat returns.

```bash
# Measure your actual 5G speeds (without SQM applied)
speedtest-cli --simple
```

| Your actual speed | CAKE limit | Why |
|---|---|---|
| 50 Mbps | 42–47 Mbps | 85–95% of actual |
| 100 Mbps | 85–95 Mbps | Leave headroom for bursts |
| Variable 5G | Start at 70% | Increase until latency rises |

**Test procedure:**

```bash
# Terminal 1: Create load
speedtest-cli

# Terminal 2: Monitor latency
ping 1.1.1.1
# Should stay < 20ms under load with SQM
# If it spikes, reduce the CAKE bandwidth limit
```

### Removing SQM

Click **Remove SQM** in the dashboard. A confirmation dialog appears since this will remove all traffic shaping. The config is preserved — only the `tc` rules are removed.

---

## API Reference

The backend exposes a RESTful API (auto-documented at `/docs`):

| Method | Endpoint | Description |
|---|---|---|
| `GET` | `/api/interfaces` | List physical interfaces with status/speed |
| `GET` | `/api/config` | Current persisted configuration |
| `PUT` | `/api/config` | Update configuration (validates, persists, does NOT apply) |
| `POST` | `/api/sqm/apply` | Apply CAKE rules using current config |
| `POST` | `/api/sqm/remove` | Remove CAKE rules |
| `GET` | `/api/sqm/status` | Parsed SQM status for both interfaces |
| `WS` | `/ws/stats` | WebSocket: pushed stats every 2 seconds |
| `GET` | `/api/health` | Health check (cake, tc, uptime, sqm_active) |

All `POST`/`PUT` endpoints return `{ success: bool, message: str }`.

---

## Security Architecture

### Least-Privilege Design

```
┌─────────────────────────────────────────┐
│  Python App (normal user)               │
│  - FastAPI + Uvicorn                    │
│  - Reads /sys/class/net/                │
│  - Manages config, WebSocket, API       │
│  - NO direct tc access                  │
├──────────────┬──────────────────────────┤
│  sqm_ctl.sh │  CAP_NET_ADMIN only       │
│  - apply    │  - Validates all args     │
│  - remove   │  - Whitelisted commands   │
│  - stats    │  - No shell interpolation │
│  - check    │  - Runs via setcap/sudoers│
└──────────────┴──────────────────────────┘
```

| Measure | Implementation |
|---|---|
| No root app | App runs as normal user, not `sudo` |
| `subprocess(shell=False)` | All commands use argument lists, never `shell=True` |
| Interface name validation | `^[a-z][a-z0-9_]{0,14}$` regex in both Pydantic and `sqm_ctl.sh` |
| Bandwidth range check | 1–10000 Mbps enforced in Pydantic and shell |
| CAKE option whitelist | Only known tokens accepted |
| Async lock | Prevents concurrent `tc apply/remove` race conditions |
| CORS restricted | `127.0.0.1` + LAN subnet only, no wildcard |

---

## Configuration

### Environment Variables

| Variable | Default | Description |
|---|---|---|
| `SQM_HOST` | `0.0.0.0` | Listen address |
| `SQM_PORT` | `8000` | Listen port |
| `SQM_CONFIG_DIR` | `/app/data` (Docker) or `.` (bare) | Config file directory |
| `SQM_LOG_LEVEL` | `info` | Uvicorn log level |
| `SQM_CORS_ORIGINS` | `http://127.0.0.1:8000,http://localhost:8000` | Allowed CORS origins |
| `SQM_CTL_PATH` | `/opt/sqm/sqm_ctl.sh` | Path to privileged helper |
| `SYS_NET_PATH` | `/sys/class/net` | Network sysfs path |
| `TC_BINARY` | `/usr/sbin/tc` | Path to `tc` binary |
| `MODPROBE_BINARY` | `/sbin/modprobe` | Path to `modprobe` binary |

### Config File (`sqm_config.json`)

```json
{
  "schema_version": 1,
  "wan_interface": "eth0",
  "lan_interface": "eth1",
  "upload_mbit": 42,
  "download_mbit": 85,
  "cake_options": "besteffort wash",
  "sqm_enabled": true,
  "cleanup_on_exit": true,
  "stats_interval_s": 2
}
```

---

## Troubleshooting

| Problem | Check | Fix |
|---|---|---|
| Dashboard unreachable | `curl http://localhost:8000/api/health` | Check container: `docker compose ps` |
| sch_cake missing | `lsmod \| grep sch_cake` | Run `sudo ./build_cake.sh` |
| SQM apply fails | `dmesg \| tail` / Dashboard log | Verify interfaces are up and distinct |
| dnsmasq not starting | `journalctl -u dnsmasq -n 20` | Check `/etc/dnsmasq.conf` syntax: `dnsmasq --test` |
| No internet from LAN | `cat /proc/sys/net/ipv4/ip_forward` | Run `sudo ./sqm_network_setup.sh status` |
| High latency under load | CAKE bandwidth limit | Must be 85–95% of actual speed; reduce it |
| Docker container can't modprobe | `/lib/modules` mount | Ensure docker-compose.yml mounts `/lib/modules:/lib/modules:ro` |
| Config corruption | App auto-recovers | Backup at `sqm_config.json.prev`, corrupt moved to `.bak` |

---

## Hardware Requirements

| Component | Minimum | Notes |
|---|---|---|
| Device | NVIDIA Jetson Nano B01 | 4GB RAM recommended |
| Boot storage | SSD (via USB/SATA) | Faster boot, more reliable than SD |
| WAN NIC | Native Gigabit Ethernet | `eth0` on the Jetson board |
| LAN NIC | USB 3.0 to Gigabit Ethernet | Must be USB 3.0 for full Gigabit throughput |
| 5G Modem | TP-Link Archer NX200 | Or any 5G CPE with Ethernet output |
| Switch | Gigabit unmanaged | 5–8 port, connected to Jetson LAN |
| Wi-Fi AP | Any 802.11ax (Wi-Fi 6) | TP-Link Archer AX3000 in AP mode |

---

## How It Works

### CAKE (Common Applications Kept Enhanced)

CAKE is a Linux qdisc (queueing discipline) designed for home routers. It combines:

- **Shaping** — Limits bandwidth to prevent buffer overflows
- **Flow isolation** — Fair bandwidth sharing between devices and flows
- **Active Queue Management** — Drops packets early to signal TCP to slow down
- **`wash`** — Clears DiffServ markings from ISP traffic that could interfere

### The tc Commands

```bash
# Upload shaping (WAN egress)
tc qdisc replace dev eth0 root cake bandwidth 42mbit besteffort wash

# Download shaping (LAN egress)
tc qdisc replace dev eth1 root cake bandwidth 85mbit besteffort wash

# Read statistics
tc -s qdisc show dev eth0
tc -s qdisc show dev eth1
```

### Why Egress on Both Interfaces?

CAKE only operates on **egress** (outgoing) traffic. On a router with two interfaces:

- **WAN egress** = packets leaving towards the modem = **Upload** from the LAN's perspective
- **LAN egress** = packets leaving towards the home devices = **Download** from the Internet's perspective

This avoids the need for Intermediate Functional Block (`ifb`) virtual interfaces, which add complexity and don't work well on all kernels.

---

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for details.

---

## Acknowledgments

- [CAKE qdisc](https://github.com/dtaht/sch_cake) by Dave Täht and the bufferbloat.net community
- [FastAPI](https://fastapi.tiangolo.com/) by Sebastián Ramírez
- [Chart.js](https://www.chartjs.org/) for real-time charting
- [Tailwind CSS](https://tailwindcss.com/) for the UI framework
