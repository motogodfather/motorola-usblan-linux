# Motorola MOTOMAGX USBLAN Linux Tool

[简体中文](README.md) | **English**

Automatic USBLAN configuration on Linux hosts for Motorola MOTOMAGX platform phones (V8, E6, Z6, E8, ZN5, etc.).

## Table of Contents

- [Background](#background)
- [Solution](#solution)
- [Technical Details](#technical-details)
- [Network Parameters](#network-parameters)
- [Usage](#usage)
- [Dependencies](#dependencies)
- [Kernel Compatibility](#kernel-compatibility)
- [Tested Platforms](#tested-platforms)
- [Directory Structure](#directory-structure)
- [Post-install Behavior](#post-install-behavior)
- [Verification](#verification)
- [Troubleshooting](#troubleshooting)

> ⚠️ **Risk Warning**: This project loads unofficial kernel modules (`zaurus` + `cdc_acm`). Although tested, loading third-party kernel modules carries a small probability of system instability or kernel crash. Back up important data before installation. The uninstall command `sudo ./motorola-usblan-setup.sh u` restores the system to its original state.

> **License**: This project is licensed under [GPL-2.0](LICENSE). Driver sources are modified from upstream Linux kernel `zaurus` and `cdc_acm` drivers.

## Background

MOTOMAGX phones use the proprietary BLAN (Belcarra USB LAN) protocol (disguised as Zaurus MDLM) for USB networking. Two obstacles exist on the Linux host side:

1. **cdc_acm grabbing the MDLM interface**: In Modem&Tools mode (PID 6425), the cdc_acm driver matches all ACM interfaces and may also grab the MDLM (BLAN) interface, preventing the zaurus driver from binding
2. **Device-side IP must be provisioned**: The phone's IP address is not hardcoded; it must be sent by the host via Belcarra Vendor Requests. The upstream zaurus driver does not send Vendor Requests

## Solution

### Modified cdc_acm DKMS driver

Compiles a modified `cdc_acm` kernel module. In Modem&Tools mode (PID 6425), the modified cdc_acm keeps binding the ACM interfaces (serial/modem functions work normally), while the MDLM interface (subclass=0a) is unbound from cdc_acm and rebound to the zaurus driver via a udev rule, enabling USBLAN.

- Module installed to `/lib/modules/$(uname -r)/updates/dkms/`, takes precedence over system default via depmod
- DKMS automatically rebuilds on kernel upgrades

### Modified zaurus DKMS driver

Adds MDLM device entries for `22b8:6424` (Modem mode), `22b8:6425` (Modem&Tools mode), and `22b8:6027` (EZX platform), enabling the zaurus driver to auto-bind BLAN network interfaces.

**Asynchronous Belcarra Vendor Request provisioning**: After a successful bind, the modified zaurus driver immediately queues the configuration task into the kernel asynchronous work queue (`delayed_work`) and returns instantly to avoid blocking host USB bus enumeration. In the background delayed work, it automatically sends the complete Belcarra Vendor Request handshake sequence (SETIP + SETMSK + SETROUTER + PING, including necessary delayed retries based on the phone's hardware state machine) via USB control transfers, configuring the IP address of the phone's `usbl0` interface. Both MOTOMAGX (6424/6425) and EZX (6027) devices are supported. Zero blocking, plug-and-play.

IP addresses can be customized via module parameters (must be valid dotted-quad IPv4; invalid values are rejected by the driver — only the Belcarra configuration is skipped with a log message, the network interface remains usable):
```
modprobe zaurus device_ip=192.168.16.2 host_ip=192.168.16.1 subnet_mask=255.255.255.248
```

### Automation

- **Purely asynchronous event-driven (udev + systemd)**: No inefficient shell polling (`sleep` etc.). udev `add|move` events precisely capture interface creation and renaming (`.link` fixed names and kernel hotplug both trigger), natively starting systemd template services for millisecond-level seamless IP configuration
- **Fixed interface name usb0**: Installation writes `/etc/systemd/network/89-motomagx-usblan.link`, fixing the interface name to `usb0` by `Driver=zaurus`. This unifies predictable-naming environments (Arch/Omarchy, kernel names like `enp194s0f3u2`) and `net.ifnames=0` environments (kernel name is already `usb0`); the NM blocklist and script detection prefer `usb0`, with `enp*`/`enx*` patterns only as fallback when `.link` misses
- **modules-load.d**: Ensures zaurus and cdc_acm are loaded at boot
- **modprobe softdep**: Ensures correct loading order of zaurus and cdc_acm
- **NetworkManager blocklist**: Prevents NM from grabbing the interface

## Technical Details

### BLAN Protocol

MOTOMAGX phones use the Belcarra USB LAN (BLAN) protocol, disguised as CDC MDLM subclass:

- **Interface class**: `0x02` (COMMUNICATIONS_INTERFACE_CLASS)
- **Interface subclass**: `0x0a` (COMMUNICATIONS_MDLM_SUBCLASS)
- **Interface protocol**: `0x00` (NO_PROTOCOL)
- **Interface description**: `Belcarra USBLAN - MDLM/BLAN`
- **BLAN GUID**: `74f03dbd-1ec1-4470-a367-7134c9f54337`
- **Device-side network interface name**: `usbl0` (defined in the phone kernel's `otg-node.h`)

### IP Address Provisioning Mechanism

The phone-side (USB Device/Gadget) IP address is **not hardcoded**; it must be provisioned by the host via Belcarra Vendor Requests:

| Vendor Request | Value | Function |
|----------------|-------|----------|
| `BELCARRA_SETIP` | 0x05 | Set device IP address |
| `BELCARRA_SETMSK` | 0x06 | Set subnet mask |
| `BELCARRA_SETROUTER` | 0x07 | Set router (gateway) IP |
| `BELCARRA_SETDNS` | 0x08 | Set DNS server |
| `BELCARRA_PING` | 0x09 | Ping (trigger notification) |

**Phone-side processing flow** (device kernel `net-fd.c`):

1. Device side `net_fd_device_request()` receives Vendor Requests and stores them in global variables
2. When SETIP, SETMSK, and SETROUTER are all set and the network is configured, triggers `net_os_config()` → `config_bh()`
3. `network_attach()` configures the `usbl0` interface via kernel ioctl and brings it UP

**Host-side implementation**:

The modified `zaurus` driver automatically sends Belcarra Vendor Requests via `usb_control_msg()` after a successful bind, configuring the phone's IP address. The upstream kernel `zaurus` driver does not send Vendor Requests; the phone kernel's `usblan.c` (Motorola proprietary driver, default IPs: Host=`172.16.0.5`, Client=`172.16.0.6`) never entered the upstream kernel.

**Vendor Request protocol format** (confirmed by actual probing):

| Field | Value | Description |
|-------|-------|-------------|
| bRequestType | 0x40 | OUT \| VENDOR \| DEVICE |
| bRequest | 0x05/0x06/0x07/0x09 | SETIP/SETMSK/SETROUTER/PING |
| wValue | (IP[0]<<8)\|IP[1] | Upper 16 bits of IP |
| wIndex | (IP[2]<<8)\|IP[3] | Lower 16 bits of IP |
| wLength | 0 | No data phase |

Example: IP `192.168.16.2` → wValue=0xC0A8, wIndex=0x1002

**Workflow**: Phone USB plugged in → zaurus binds MDLM interface → Vendor Requests automatically sent to configure phone IP → udev configures host IP → connection ready. Fully automatic, no Windows needed.

### USB Product IDs

| PID | Mode | Interface layout | Note |
|-----|------|------------------|------|
| 0x6424 | Modem (BLAN only) | 1 MDLM interface (subclass=0a) | high-speed enumeration |
| 0x6425 | Modem&Tools (ACM+BLAN) | 2 ACM interfaces + 1 MDLM interface | full-speed enumeration |
| 0x6426 | Storage | 1 Mass Storage interface (Bulk-Only) | standard USB drive mode, not USBLAN |
| 0x6027 | EZX (BLAN only) | 1 MDLM interface (subclass=0a) | EZX platform device |

Vendor ID: `0x22b8` (Motorola)

> **Note**: Both 6424 and 6425 modes are tested and working. Mode 6425 additionally provides ACM serial ports (modem/AT commands); mode 6424 provides only the BLAN network interface.

## Network Parameters

### MOTOMAGX (V8, Z6, E8, ZN5, etc. — PID 6424/6425)

| Parameter | Value | Description |
|-----------|-------|-------------|
| Phone IP | 192.168.16.2 | Auto-provisioned by the modified zaurus driver via Belcarra Vendor Request |
| PC IP | 192.168.16.1 | Auto-configured on the host |
| Subnet mask | /29 (255.255.255.248) | Small 8-IP subnet |

### EZX (A1200, E6, ROKR E6, etc. — PID 6027)

| Parameter | Value | Description |
|-----------|-------|-------------|
| Phone IP | 192.168.1.2 | Hardcoded in phone firmware, cannot be changed via Vendor Request |
| PC IP | 192.168.1.1 | Auto-configured after PID detection on the host |
| Subnet mask | /24 (255.255.255.0) | |

> **Note**: There are contradictory descriptions of the EZX (6027) phone IP source — this table says "hardcoded in firmware, cannot be changed via Vendor Request", while the driver comment (EZX section of zaurus.c) says "EZX requires Vendor Request provisioning". This model has not been tested; we conservatively follow this table until verified by someone with a real device.

> **Tip**: The installation script auto-detects the connected device type (PID); no manual distinction needed.

## Usage

```bash
# Install persistent configuration (run once after OS reinstall)
sudo ./motorola-usblan-setup.sh i

# Check status
./motorola-usblan-setup.sh s

# Manual connect (if systemd didn't run automatically)
sudo ./motorola-usblan-setup.sh c

# Uninstall all configuration, restore system to original state
sudo ./motorola-usblan-setup.sh u
```

Short commands also work: `i` = install, `u` = uninstall, `s` = status, `c` = connect

> On systems without sudo enabled (e.g., Omarchy), run with `pkexec ./motorola-usblan-setup.sh i` (graphical authorization popup).

## Dependencies

Debian/Ubuntu/Mint:

```bash
sudo apt install dkms build-essential linux-headers-$(uname -r)
```

Arch family (Omarchy, CachyOS, etc.):

```bash
sudo pacman -S dkms base-devel
```
Kernel headers come with the kernel package (`/lib/modules/$(uname -r)/build` must exist for compilation).

Fedora / RHEL / Rocky / AlmaLinux:

```bash
sudo dnf install dkms kernel-devel gcc make
```

openSUSE / SUSE Linux Enterprise:

```bash
sudo zypper install dkms kernel-devel gcc make
```

> **NixOS**: This project relies on DKMS (writes to `/usr/src`), incompatible with NixOS's immutable filesystem. To use on NixOS, see [NixOS Wiki: DKMS](https://nixos.wiki/wiki/DKMS) for manual configuration.

## Kernel Compatibility

The installation script auto-detects the kernel version and chooses the best approach:

| Kernel version | zaurus driver | cdc_acm driver | 6424/6027 modes | 6425 mode |
|---------------|---------------|----------------|-----------------|-----------|
| **≥ 6.6** | ✅ DKMS install | ✅ DKMS install | ✅ Plug-and-play | ✅ Plug-and-play |
| **2.6.22 ~ 6.5** | ✅ DKMS install | ⏭ Skipped (udev alternative) | ✅ Plug-and-play | ✅ udev unbind/bind |

- **zaurus driver** (core): Uses kernel APIs (`delayed_work`, `kzalloc`, `usb_control_msg`) stable since Linux 2.6.22 (2007), compatible with all mainstream distros
- **cdc-acm driver** (auxiliary): Copied from current kernel source, uses `kzalloc_obj()` and other 6.6+ APIs. The installation script skips it on older kernels, using the udev `unbind/bind` approach instead to handle MDLM interface grabbing in 6425 mode — functionally equivalent

## Tested Platforms

| Distro | Kernel | 6424 mode | 6425 mode | Tested |
|--------|--------|-----------|-----------|--------|
| Ubuntu 26.04 LTS | 7.0.0-30 | ✅ Working | ✅ Working | — |
| Omarchy 4.5 (Arch family) | 7.2.8-9-omarchy | ✅ Working | ✅ Working | 2026-10 |
| Pop!_OS 26.04 LTS x86_64 | 7.2.15-76070215-generic | ✅ Working | ✅ Working | 2026-12 |

> ⚠️ Other distributions (Fedora, openSUSE, Debian, etc.) are **untested**. Dependency install commands and kernel compatibility checks are adapted, but the installation flow and runtime behavior have not been verified in practice. Feedback from testers is welcome.

## Directory Structure

```
motorola-usblan-linux/
├── LICENSE                                 # GPL-2.0 full text (same as kernel drivers)
├── motorola-usblan-setup.sh                # One-click install/uninstall script
└── dkms/
    ├── cdc-acm-motomagx/                   # Installed only on kernel ≥ 6.6
    │   ├── dkms.conf                       # DKMS config
    │   └── 1.0.0/
    │       ├── Makefile                    # Build file
    │       ├── cdc-acm.c                   # Modified cdc_acm source
    │       └── cdc-acm.h                   # Header file
    └── zaurus-motomagx/                    # Core driver, compatible with 2.6.22+
        ├── dkms.conf                       # DKMS config
        └── 1.0.0/
            ├── Makefile                    # Build file
            └── zaurus.c                    # Modified zaurus source
```

## Post-install Behavior

- On phone USB plug-in, zaurus auto-binds the BLAN (MDLM) interface
- Phone-side IP auto-provisioned asynchronously via Belcarra Vendor Request by the zaurus driver
- Host-side IP auto-configured per device type (PID)
- Fully automatic, no Windows needed, plug-and-play
- Host interface fixed as usb0 (systemd .link, effective together with NM blocklist)
- Survives reboots and kernel upgrades

On systems with Secure Boot enabled, DKMS modules must be signed. DKMS usually generates an MOK certificate at install time; import it and confirm enrollment in the blue MOK screen after reboot:

```bash
mokutil --import /var/lib/dkms/mok.pub
```

(Or temporarily disable Secure Boot to complete installation)

## Verification

```bash
# Status check (should show usb0 + 192.168.16.1/29 etc. host-side config)
./motorola-usblan-setup.sh s

# MOTOMAGX (V8, Z6, E8, etc.)
telnet 192.168.16.2

# EZX (A1200, E6, etc.)
telnet 192.168.1.2
```

All three platforms are field-tested: 2026-10 (Omarchy, kernel `7.2.8-9-omarchy`), 2026-12 (Pop!_OS 26.04, kernel `7.2.15-76070215-generic`), and Ubuntu 26.04 LTS (kernel `7.0.0-30`). Both 6424 and 6425 modes are plug-and-play with `ping`/`telnet` fully working.

## Troubleshooting

### DKMS build failure

**Symptom**: `dkms install` errors during installation; module not installed.

**Cause**: Missing or mismatched kernel headers.

**Fix**:
```bash
# Confirm headers exist
ls /lib/modules/$(uname -r)/build

# Install headers
sudo apt install linux-headers-$(uname -r)    # Debian/Ubuntu
sudo pacman -S linux-headers                 # Arch
sudo dnf install kernel-devel                 # Fedora
sudo zypper install kernel-devel             # openSUSE
```

### Module load failure / Secure Boot rejection

**Symptom**: `modprobe zaurus` returns `Operation not permitted`, or `dmesg` shows `Required key not available` after loading.

**Cause**: With Secure Boot enabled, DKMS modules must be signed to load.

**Fix**:
```bash
# Check Secure Boot state
mokutil --sb-state

# Import the DKMS-generated MOK certificate
sudo mokutil --import /var/lib/dkms/mok.pub
# Confirm enrollment in the blue MOK screen after reboot

# Or temporarily disable Secure Boot to complete installation
```

### IP unreachable / phone not responding to ping

**Symptom**: Host-side IP configured (`192.168.16.1`), but `ping 192.168.16.2` gets no response.

**Cause**: Phone's `usbl0` interface has no IP, or Vendor Requests were not delivered successfully.

**Fix**:
```bash
# Check if phone IP was provisioned
journalctl -k | grep -i belcarra

# If the log shows STALL retries, the phone-side Gadget driver wasn't ready
# Unplug and replug the USB cable to retry

# Check phone-side interface status
ping 192.168.16.2
```

### NetworkManager grabbing the interface

**Symptom**: On phone plug-in, NM takes over the `usb0` interface, causing IP conflict.

**Cause**: NM blocklist config not effective, or NM too old to support `conf.d`.

**Fix**:
```bash
# Confirm the NM blocklist config exists
cat /etc/NetworkManager/conf.d/99-motorola-usblan-unmanaged.conf

# Reload NM config
sudo nmcli general reload

# Manually unmanage
nmcli device set usb0 managed no
```

### Phone repeatedly disconnecting

**Symptom**: USB connection unstable; interface repeatedly registers/unregisters.

**Cause**:
- 0x6425 (Modem&Tools) mode enumerates at full-speed; low USB speed is prone to disconnections
- Poor quality USB cable

**Fix**:
- Prefer **Tools Mode (0x6424)**, which enumerates at high-speed and is more stable
- Use a good quality USB cable

### Residual files after uninstall

**Symptom**: Files remain after uninstalling.

**Fix**:
```bash
sudo ./motorola-usblan-setup.sh u
# Check for residual files
ls /etc/udev/rules.d/51-motorola-usblan.rules \
   /etc/systemd/system/motorola-usblan@.service \
   /etc/NetworkManager/conf.d/99-motorola-usblan-unmanaged.conf \
   /etc/systemd/network/89-motomagx-usblan.link 2>/dev/null
```
