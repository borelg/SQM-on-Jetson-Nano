# SQM Network Configuration Guide

## Complete Home Network Setup: NX200 → Jetson Nano → Switch → AX3000 AP

---

## 1. Network Architecture Overview

```
┌─────────────────────────────────────────────────────────────────────────┐
│                         INTERNET (5G NSA)                               │
│                         N78 + B7 bands                                  │
└──────────────────────────────┬──────────────────────────────────────────┘
                               │
                               │ 5G radio
                               ▼
                 ┌──────────────────────────┐
                 │   TP-Link NX200          │
                 │   5G Modem/Router        │
                 │   IP: 192.168.1.1       │
                 │   DHCP: 192.168.1.x     │
                 │   NAT: ✓ (edge)         │
                 │   DNS forwarder: ✓      │
                 └──────────┬───────────────┘
                            │ Ethernet cable
                            │ (WAN uplink)
                            ▼
                 ┌──────────────────────────┐
                 │   Jetson Nano B01        │
                 │   SQM / CAKE Router      │
                 │                          │
                  │   eth0 (WAN/NIC1)        │  ← CAKE upload shaping
                  │   IP: 192.168.1.32      │
                 │                          │
                 │   enx... (LAN/NIC2)      │  ← CAKE download shaping
                 │   IP: 192.168.2.1       │
                 │   DHCP: 192.168.2.x     │
                 │   NAT: ✓ (masquerade)   │
                 │   DNS: dnsmasq          │
                 └──────────┬───────────────┘
                            │ Ethernet cable
                            │ (LAN downlink)
                            ▼
                 ┌──────────────────────────┐
                 │   Unmanaged Switch       │
                 │   ( Gigabit, 5-8 port )  │
                 └──┬────┬────┬────────────┘
                    │    │    │
          ┌────────┘    │    └──────────┐
          ▼             ▼               ▼
   ┌────────────┐ ┌──────────┐  ┌──────────────────┐
   │  Wired PC  │ │ Wired PC │  │ TP-Link AX3000   │
   │  Static IP │ │ DHCP     │  │ Access Point mode │
   │            │ │          │  │ IP: 192.168.2.2  │
   └────────────┘ └──────────┘  └──────┬───────────┘
                                       │ Wi-Fi 6
                                       ▼
                              ┌──────────────────┐
                              │ Wireless devices │
                              │ (phones, laptops,│
                              │  tablets, etc.)  │
                              └──────────────────┘
```

### Subnet Plan

| Subnet | Range | Purpose | DHCP Server |
|---|---|---|---|
| WAN | 192.168.1.0/24 | NX200 ↔ Jetson link | NX200 |
| LAN | 192.168.2.0/24 | Home devices | Jetson (dnsmasq) |

### IP Address Assignments

| Device | IP | Type | Notes |
|---|---|---|---|
| NX200 | 192.168.1.1 | Static (factory) | 5G modem/router |
| Jetson eth0 (WAN) | 192.168.1.32 | Static | Facing the modem |
| Jetson enx... (LAN) | 192.168.2.1 | Static | Facing the LAN, gateway for all home devices |
| AX3000 (AP) | 192.168.2.2 | Static | Wi-Fi access point |
| Wired PC (static) | 192.168.2.10–50 | Manual | See Section 7 |
| DHCP pool | 192.168.2.100–200 | DHCP (Jetson) | Automatic |
| DNS | 1.1.1.1, 8.8.8.8 | — | Public DNS (avoids NX200 DNS latency) |

---

## 2. TP-Link NX200 Configuration

### 2.1 Access the Admin Panel

1. Connect a computer directly to one of the NX200's LAN ports (or connect via its Wi-Fi).
2. Open a browser and go to **http://192.168.1.1**
3. Log in with your admin password (set during first setup, or use the Tether app).

### 2.2 LAN Settings

Go to **Advanced → Network → LAN**:

| Setting | Value |
|---|---|
| LAN IP Address | `192.168.1.1` |
| Subnet Mask | `255.255.255.0` |

> Keep the defaults. The NX200 is the gateway for the WAN subnet.

### 2.3 DHCP Server

Go to **Advanced → Network → DHCP Server**:

| Setting | Value |
|---|---|
| DHCP Server | **Enabled** |
| Start IP | `192.168.1.100` |
| End IP | `192.168.1.200` |
| Lease Time | 120 minutes (default) |
| Default Gateway | `192.168.1.1` (auto) |
| Primary DNS | `1.1.1.1` |
| Secondary DNS | `8.8.8.8` |

### 2.4 DHCP Address Reservation for the Jetson

Go to **Advanced → Network → Address Reservation**:

Add a reservation so the Jetson always gets the same IP on the WAN side:

| Setting | Value |
|---|---|
| MAC Address | The MAC address of the Jetson's **eth0** port |
| Reserved IP | `192.168.1.32` |
| Description | `Jetson-Nano-WAN` |

> **Note:** Since the Jetson uses a static IP (not DHCP), this reservation is optional but recommended as a safety net — it prevents the NX200 from assigning .32 to another device if the Jetson is temporarily disconnected.

> **How to find the MAC:** On the Jetson, run `cat /sys/class/net/eth0/address`

### 2.5 Wi-Fi

If you want to use the NX200's Wi-Fi for devices that sit **before** the SQM (not recommended — they won't benefit from Bufferbloat control):

- You can leave it enabled with a different SSID (e.g., `5G-Direct-NoSQM`)
- Or disable it entirely if all devices should go through the Jetson

### 2.6 Firewall / NAT

Leave the NX200's firewall and NAT **enabled**. It is the edge router facing the internet.

The NX200 performs the **first NAT** (private 192.168.1.x → public 5G IP). The Jetson will perform a **second NAT** (192.168.2.x → 192.168.1.32). This double-NAT is acceptable for a home network — the overhead is negligible and it avoids the need for static routes on the NX200 (which it doesn't support).

> **Double-NAT impact:** None for web browsing, streaming, video calls. Minor potential issues with some P2P protocols or UPnP — neither of which is relevant to a Bufferbloat-focused setup.

---

## 3. Jetson Nano Network Configuration

The Jetson runs L4T (Ubuntu 18.04) which uses **`/etc/network/interfaces`** (ifupdown), not netplan.

### 3.1 Identify Your LAN Interface Name

The USB 3.0 Ethernet adapter gets a name like `enx001122334455` (based on its MAC address). Find it:

```bash
ls /sys/class/net/
# You'll see: lo  eth0  enx001122334455
```

Write down the `enx...` name — you'll use it below.

### 3.2 Configure Network Interfaces

Edit `/etc/network/interfaces`:

```bash
sudo nano /etc/network/interfaces
```

Replace the contents with:

```autoconf
# Loopback
auto lo
iface lo inet loopback

# WAN interface — connected to NX200 modem
auto eth0
iface eth0 inet static
    address 192.168.1.32
    netmask 255.255.255.0
    gateway 192.168.1.1
    dns-nameservers 1.1.1.1 8.8.8.8

# LAN interface — connected to home switch
auto enx001122334455
iface enx001122334455 inet static
    address 192.168.2.1
    netmask 255.255.255.0
```

> **Important:** Replace `enx001122334455` with your actual USB-LAN interface name from Step 3.1.

Apply immediately:

```bash
sudo ifdown eth0 && sudo ifup eth0
sudo ifdown enx001122334455 && sudo ifup enx001122334455
```

Or reboot:

```bash
sudo reboot
```

Verify:

```bash
ip addr show eth0
# Should show an IP in 192.168.1.x (from NX200 DHCP)

ip addr show enx001122334455
# Should show 192.168.2.1

ip route
# Should show default via 192.168.1.1 dev eth0
```

### 3.3 Enable IP Forwarding

The Jetson must route packets between the WAN and LAN interfaces.

```bash
# Enable immediately
sudo sysctl -w net.ipv4.ip_forward=1

# Make it persistent across reboots
echo "net.ipv4.ip_forward=1" | sudo tee -a /etc/sysctl.d/99-sqm-router.conf
sudo sysctl -p /etc/sysctl.d/99-sqm-router.conf
```

Verify:

```bash
cat /proc/sys/net/ipv4/ip_forward
# Should output: 1
```

### 3.4 Configure NAT (Masquerade)

The Jetson must NAT outgoing traffic so that home devices (192.168.2.x) can reach the internet through the NX200's 192.168.1.x subnet.

Install iptables-persistent:

```bash
sudo apt-get install -y iptables-persistent
```

Apply the NAT rules:

```bash
# Masquerade outgoing traffic on the WAN interface
sudo iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE

# Allow forwarding from LAN to WAN (and back for established connections)
sudo iptables -A FORWARD -i enx001122334455 -o eth0 -j ACCEPT
sudo iptables -A FORWARD -i eth0 -o enx001122334455 -m state --state RELATED,ESTABLISHED -j ACCEPT

# Allow forwarding within LAN (switch ↔ AP)
sudo iptables -A FORWARD -i enx001122334455 -o enx001122334455 -j ACCEPT
```

Save rules to persist across reboots:

```bash
sudo netfilter-persistent save
```

Verify:

```bash
sudo iptables -t nat -L POSTROUTING -v
# Should show MASQUERADE on eth0

sudo iptables -L FORWARD -v
# Should show the three forwarding rules
```

### 3.5 Install and Configure dnsmasq (DHCP + DNS)

The Jetson acts as DHCP server and DNS forwarder for the LAN.

```bash
sudo apt-get install -y dnsmasq
```

Edit `/etc/dnsmasq.conf`:

```bash
sudo nano /etc/dnsmasq.conf
```

Add the following at the end of the file:

```dnsmasq
# ── Interface binding ──────────────────────────────────
# Only listen on the LAN interface (never on WAN/loopback)
interface=enx001122334455
bind-interfaces

# ── DHCP Settings ───────────────────────────────────────
# DHCP range: 192.168.2.100 to 192.168.2.200
# Subnet mask: 255.255.255.0
# Lease: 12 hours
dhcp-range=192.168.2.100,192.168.2.200,255.255.255.0,12h

# Default gateway for clients
dhcp-option=option:router,192.168.2.1

# DNS servers (public — bypasses NX200 DNS for lower latency)
dhcp-option=option:dns-server,1.1.1.1,8.8.8.8

# ── DNS Settings ───────────────────────────────────────
# Forward DNS queries to public resolvers
server=1.1.1.1
server=8.8.8.8
server=1.0.0.1

# Cache size
cache-size=1000

# ── Static Leases ──────────────────────────────────────
# Assign fixed IPs to specific devices by MAC address
# Format: dhcp-host=<MAC>,<IP>,<hostname>

# TP-Link AX3000 Access Point
# dhcp-host=AA:BB:CC:DD:EE:FF,192.168.2.2,ax3000-ap

# Desktop PC (wired, static)
# dhcp-host=11:22:33:44:55:66,192.168.2.10,desktop-pc

# Another PC (wired, static)
# dhcp-host=77:88:99:AA:BB:CC,192.168.2.11,work-laptop

# ── Logging ────────────────────────────────────────────
log-queries
log-dhcp
log-facility=/var/log/dnsmasq.log
```

> **Important:** Replace `enx001122334455` with your actual USB-LAN interface name. Uncomment and fill in the `dhcp-host=` lines for your devices with their real MAC addresses.

Restart dnsmasq:

```bash
sudo systemctl restart dnsmasq
sudo systemctl enable dnsmasq
```

Verify it's listening:

```bash
sudo ss -ulnp | grep dnsmasq
# Should show dnsmasq listening on 192.168.2.1:67 (DHCP) and 192.168.2.1:53 (DNS)
```

---

## 4. Unmanaged Switch Configuration

No configuration needed. Plug in:

- **Uplink port** → Ethernet cable from Jetson's LAN interface (enx...)
- **Downlink ports** → Wired PCs and the AX3000 AP

> Use a **Gigabit** switch. If it supports **Green Ethernet / EEE (Energy Efficient Ethernet)**, consider disabling it — EEE can cause packet loss and increased latency under light load, which defeats the purpose of SQM. Check the switch's datasheet or DIP switches.

---

## 5. TP-Link AX3000 (Access Point Mode)

### 5.1 Switch to AP Mode

1. Connect a computer to one of the AX3000's LAN ports.
2. Open a browser and go to **http://192.168.0.1** (its default IP in router mode).
3. Log in with your admin password.
4. Go to **Advanced → Operation Mode**.
5. Select **Access Point**.
6. Click **Save** and wait for the reboot.

> In AP mode, the AX3000 **automatically disables** its DHCP server and NAT. It becomes a transparent Layer-2 bridge between Wi-Fi clients and the wired network.

### 5.2 Assign a Static Management IP

After the reboot, the AX3000 will try to get an IP via DHCP from the upstream network (the Jetson's LAN). However, for reliable management access, assign a static IP:

1. Reconnect to the AX3000 (it may have a new IP now — check the Jetson's DHCP lease list or use the Tether app).
2. Go to **Advanced → Network → LAN**.
3. Set:

| Setting | Value |
|---|---|
| IP Address | `192.168.2.2` |
| Subnet Mask | `255.255.255.0` |

4. Save and reboot the AX3000.

> After this, you can always access the AX3000 admin panel at **http://192.168.2.2** from any device on the LAN.

### 5.3 Wi-Fi Configuration

Go to **Wireless → Wireless Settings**:

| Setting | Recommended Value |
|---|---|
| 2.4 GHz SSID | `YourNetwork-2.4G` |
| 5 GHz SSID | `YourNetwork-5G` |
| Security | WPA2-PSK (or WPA3 if all clients support it) |
| Password | Your chosen password |
| Channel (5 GHz) | Auto, or manually pick a clean channel (36, 40, 44, 48 for low; 149, 153, 157, 161 for high) |
| Channel Width (5 GHz) | 160 MHz (if available) or 80 MHz |
| Channel (2.4 GHz) | 1, 6, or 11 (pick the least congested) |
| Channel Width (2.4 GHz) | 20 MHz (avoid 40 MHz on 2.4 GHz — it causes interference) |

### 5.4 Disable WPS

Go to **Advanced → WPS** and disable it. WPS is a security risk and serves no purpose in AP mode.

---

## 6. SQM Dashboard Configuration

With the network infrastructure in place, configure the SQM/CAKE rules via the dashboard:

### 6.1 Access the Dashboard

Open a browser on any device on the LAN (wired or Wi-Fi) and go to:

```
http://192.168.2.1:8000
```

### 6.2 Set Interfaces

| Dropdown | Select |
|---|---|
| WAN Interface (Upload) | `eth0` |
| LAN Interface (Download) | `enx001122334455` (your USB-LAN) |

### 6.3 Set Bandwidth Limits

Measure your actual 5G speeds first:

```bash
# On the Jetson (without SQM applied):
speedtest-cli --simple
```

Then set CAKE bandwidth to **85–95% of your measured speeds**. This is critical — if you set the limit too close to the actual bandwidth, CAKE cannot absorb bursts and Bufferbloat returns.

| Field | Value | How to determine |
|---|---|---|
| Upload Limit | e.g., `40` Mbps | 85-95% of your measured upload speed |
| Download Limit | e.g., `85` Mbps | 85-95% of your measured download speed |

> **Example:** If your 5G link gives 50 Mbps down and 45 Mbps up, set Download = 42-47 and Upload = 38-42. Start conservative (85%), then increase gradually until you see latency rise under load.

### 6.4 Apply Rules

Click **Save Config**, then **Apply SQM**. The status should change to **ACTIVE** (green).

### 6.5 Verify SQM Is Working

From a computer on the LAN, run a Bufferbloat test while the network is under load:

```bash
# Terminal 1: Start a speed test (creates load)
speedtest-cli

# Terminal 2: Monitor latency to a stable target
ping 1.1.1.1
```

**Without SQM:** Ping latency spikes to +100–600ms during the speed test.

**With SQM (correctly configured):** Ping latency stays under +10–20ms during the speed test.

You can also use the Waveform Bufferbloat test: https://www.waveform.com/tools/bufferbloat

---

## 7. Device Configuration on the LAN

All devices on the LAN (192.168.2.x) use the Jetson as their gateway.

### 7.1 Devices That Need Static IPs

For devices that must always have the same IP (servers, desktops, network equipment):

**Option A — Configure on the device itself:**

| Setting | Value |
|---|---|
| IP Address | `192.168.2.10` (or any in .2–.99 range) |
| Subnet Mask | `255.255.255.0` |
| Default Gateway | `192.168.2.1` |
| DNS Server 1 | `1.1.1.1` |
| DNS Server 2 | `8.8.8.8` |

**Option B — Use dnsmasq static lease (recommended):**

Add a line to `/etc/dnsmasq.conf` on the Jetson:

```dnsmasq
dhcp-host=AA:BB:CC:DD:EE:FF,192.168.2.10,desktop-pc
```

Then restart dnsmasq:

```bash
sudo systemctl restart dnsmasq
```

This way, the device still uses DHCP but always receives the same IP. This is the **preferred method** because:
- The device's DNS and gateway settings are always correct
- You can change the gateway or DNS centrally from dnsmasq
- No manual per-device configuration if you reinstall

### 7.2 Devices That Use DHCP

No configuration needed. Plug in (wired) or connect to Wi-Fi, and the Jetson's dnsmasq will assign:
- IP in the 192.168.2.100–200 range
- Gateway: 192.168.2.1
- DNS: 1.1.1.1, 8.8.8.8

### 7.3 IP Range Summary

| Range | Purpose | Assignment Method |
|---|---|---|
| 192.168.2.1 | Jetson LAN (gateway) | Static (interfaces file) |
| 192.168.2.2 | AX3000 AP management | Static (on the AP) |
| 192.168.2.3–9 | Reserved for future network gear | — |
| 192.168.2.10–99 | Static-IP devices | Manual or dnsmasq lease |
| 192.168.2.100–200 | DHCP pool | Automatic (dnsmasq) |
| 192.168.2.201–254 | Reserved for expansion | — |

---

## 8. NAT and Packet Flow Diagram

Understanding where NAT happens is important for debugging:

```
Outbound packet flow (PC → Internet):

  PC (192.168.2.10)
    → Switch
    → Jetson LAN (enx... / 192.168.2.1)
      → NAT #2: 192.168.2.10 → 192.168.1.32  [iptables MASQUERADE]
      → CAKE upload shaping (eth0 egress)
    → Jetson WAN (eth0 / 192.168.1.2)
    → NX200 (192.168.1.1)
      → NAT #1: 192.168.1.2 → <public 5G IP>  [NX200 firmware]
    → Internet

Inbound packet flow (Internet → PC):

  Internet
    → NX200
      → NAT #1: <public 5G IP> → 192.168.1.32
    → Jetson WAN (eth0)
      → CAKE download shaping happens here as egress on LAN interface
      → NAT #2: 192.168.1.32 → 192.168.2.10
    → Jetson LAN (enx...)
    → Switch
    → PC
```

> **Why double NAT is acceptable here:** The Jetson's NAT is lightweight (Linux kernel, <1ms per packet). The NX200's NAT is the edge firewall. There is no UPnP requirement in this architecture. Port forwarding, if ever needed, is configured on **both** devices (NX200 → Jetson, then Jetson → target device).

---

## 9. Firewall Hardening (Optional but Recommended)

The NX200 handles the edge firewall. However, adding basic filtering on the Jetson protects the LAN side:

```bash
# Drop invalid packets
sudo iptables -A INPUT -m state --state INVALID -j DROP

# Allow established/related on WAN
sudo iptables -A INPUT -i eth0 -m state --state ESTABLISHED,RELATED -j ACCEPT

# Allow SSH from LAN
sudo iptables -A INPUT -i enx001122334455 -p tcp --dport 22 -j ACCEPT

# Allow SSH from WAN subnet (for management from NX200 side)
sudo iptables -A INPUT -i eth0 -s 192.168.1.0/24 -p tcp --dport 22 -j ACCEPT

# Allow ping from WAN subnet
sudo iptables -A INPUT -i eth0 -s 192.168.1.0/24 -p icmp --icmp-type echo-request -j ACCEPT

# Allow ping from LAN
sudo iptables -A INPUT -i enx001122334455 -p icmp --icmp-type echo-request -j ACCEPT

# Allow SQM Dashboard from LAN
sudo iptables -A INPUT -i enx001122334455 -p tcp --dport 8000 -j ACCEPT

# Allow SQM Dashboard from WAN subnet (for setup/management before LAN is configured)
sudo iptables -A INPUT -i eth0 -s 192.168.1.0/24 -p tcp --dport 8000 -j ACCEPT

# Allow DHCP and DNS from LAN
sudo iptables -A INPUT -i enx001122334455 -p udp --dport 67 -j ACCEPT
sudo iptables -A INPUT -i enx001122334455 -p udp --dport 53 -j ACCEPT
sudo iptables -A INPUT -i enx001122334455 -p tcp --dport 53 -j ACCEPT

# Drop everything else on WAN
sudo iptables -A INPUT -i eth0 -j DROP

# Save
sudo netfilter-persistent save
```

---

## 10. NIC Offloading — Critical for CAKE Performance

**If you skip this section, CAKE will NOT work properly.** You will see Bufferbloat grades of B or C instead of A+.

### Why offloading breaks CAKE

Linux NIC drivers enable **TSO** (TCP Segmentation Offload), **GSO** (Generic Segmentation Offload), and **GRO** (Generic Receive Offload) by default. These features batch packets into large 64KB segments before handing them to the driver. This is great for throughput on a normal host, but **disastrous for a router running CAKE**:

- **TSO/GSO on egress**: The kernel passes a single 64KB segment to the NIC. CAKE sees it as one "packet" and schedules it. The NIC then splits it into ~44 individual MTU-sized packets and transmits them all in a burst — completely bypassing CAKE's pacing.
- **GRO on ingress**: Incoming packets are merged into large chunks before being forwarded. CAKE on the egress side then sees oversized segments, not individual packets, making per-flow fairness and bandwidth calculations inaccurate.
- **Ethernet flow control (pause frames)**: If the NIC receives a PAUSE frame from the modem, it buffers packets instead of dropping them. CAKE needs drops to signal TCP to slow down — if the NIC buffers instead, Bufferbloat returns.

### How to disable offloading

The setup script (`sqm_network_setup.sh`) and `sqm_ctl.sh` now handle this automatically. But if you need to do it manually:

```bash
# Disable TSO, GSO, GRO on both interfaces
sudo ethtool -K eth0 tso off gso off gro off
sudo ethtool -K enx001122334455 tso off gso off gro off

# Disable RX/TX checksum offloading (some NICs need this too)
sudo ethtool -K eth0 rx off tx off
sudo ethtool -K enx001122334455 rx off tx off

# Reduce ring buffer sizes (smaller buffers = less driver-level bloat)
sudo ethtool --set-ring eth0 rx 512 tx 512
sudo ethtool --set-ring enx001122334455 rx 512 tx 512
```

### Make it persistent across reboots

Add `post-up` commands to `/etc/network/interfaces` (the setup script does this automatically):

```
iface eth0 inet static
    address 192.168.1.32
    netmask 255.255.255.0
    gateway 192.168.1.1
    post-up ethtool -K eth0 tso off gso off gro off 2>/dev/null || true
    post-up ethtool -K eth0 rx off tx off 2>/dev/null || true
    post-up ethtool --set-ring eth0 rx 512 tx 512 2>/dev/null || true

iface enx001122334455 inet static
    address 192.168.2.1
    netmask 255.255.255.0
    post-up ethtool -K enx001122334455 tso off gso off gro off 2>/dev/null || true
    post-up ethtool -K enx001122334455 rx off tx off 2>/dev/null || true
    post-up ethtool --set-ring enx001122334455 rx 512 tx 512 2>/dev/null || true
```

### Verify offloading is disabled

```bash
ethtool -k eth0 | grep -E "tcp-segmentation|generic-segmentation|generic-receive"
# All should say "off"

ethtool -k enx001122334455 | grep -E "tcp-segmentation|generic-segmentation|generic-receive"
# All should say "off"
```

> **Performance note:** Disabling offloading reduces maximum throughput by ~10-15% on Gigabit links because the CPU must now handle segmentation. This is irrelevant for 5G FWA (typically 50-300 Mbps) — the CPU overhead is negligible. For CAKE to work correctly, the kernel MUST see individual packets, not batches.

---

## 11. Troubleshooting Checklist

### No internet from LAN devices

```bash
# On the Jetson, verify each layer:

# 1. WAN has an IP from NX200?
ip addr show eth0 | grep inet

# 2. LAN interface is up?
ip addr show enx001122334455 | grep inet

# 3. IP forwarding enabled?
cat /proc/sys/net/ipv4/ip_forward

# 4. NAT rule present?
sudo iptables -t nat -L POSTROUTING -v

# 5. Can Jetson reach the internet?
ping -c 3 1.1.1.1

# 6. Can Jetson reach NX200?
ping -c 3 192.168.1.1

# 7. Is dnsmasq running?
sudo systemctl status dnsmasq
```

### DHCP not working

```bash
# Check dnsmasq is listening on the LAN interface
sudo ss -ulnp | grep :67

# Check dnsmasq logs
sudo tail -f /var/log/dnsmasq.log
```

### SQM not reducing latency

```bash
# 1. Verify CAKE is active on both interfaces
tc -s qdisc show dev eth0
tc -s qdisc show dev enx001122334455

# 2. Check that bandwidth limits are set correctly (85-95% of actual speed)
# If your line is 50Mbps down and you set 50Mbps, CAKE can't help.
# Reduce the limit.

# 3. Verify the sch_cake module is loaded
lsmod | grep sch_cake

# 4. MOST IMPORTANT: Verify NIC offloading is DISABLED
# If these show "on", CAKE cannot pace packets correctly
ethtool -k eth0 | grep -E "tcp-segmentation|generic-segmentation|generic-receive"
ethtool -k enx001122334455 | grep -E "tcp-segmentation|generic-segmentation|generic-receive"
# All must be "off" — if not, run:
#   sudo ethtool -K eth0 tso off gso off gro off
#   sudo ethtool -K enx001122334455 tso off gso off gro off
```

### Cannot access the SQM Dashboard

```bash
# Check the container is running
docker ps

# Check the service is listening
ss -tlnp | grep 8000

# Try from the Jetson itself
curl http://127.0.0.1:8000/api/health
```

---

## 12. Complete Setup Order (Step-by-Step Checklist)

1. **NX200:** Connect and verify internet works. Note its LAN IP (192.168.1.1).
2. **NX200:** Add DHCP reservation for Jetson's eth0 MAC → 192.168.1.32 (optional safety net).
3. **NX200:** Set DNS to 1.1.1.1 / 8.8.8.8 in the DHCP settings.
4. **Jetson:** Connect eth0 to NX200.
5. **Jetson:** Connect USB-LAN adapter. Note the interface name (`eth1` or `enx...`).
6. **Jetson:** Run `sudo ./sqm_network_setup.sh` → Setup (interactive, handles all configuration).
7. **Switch:** Connect Jetson LAN to uplink port.
8. **AX3000:** Switch to AP mode. Assign static 192.168.2.2. Configure Wi-Fi.
9. **AX3000:** Connect to switch.
10. **Wired PCs:** Connect to switch (DHCP or static as needed).
11. **Wireless devices:** Connect to AX3000's Wi-Fi.
12. **Test:** Run a Bufferbloat test (speedtest + ping simultaneously).
13. **Tune:** Adjust CAKE bandwidth limits in the dashboard until latency stays low under load.
