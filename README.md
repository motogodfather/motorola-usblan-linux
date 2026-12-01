# Motorola MOTOMAGX USBLAN Linux 工具

**简体中文** | [English](README_EN.md)

为 Motorola MOTOMAGX 平台手机（V8, E6, Z6, E8, ZN5 等）提供 Linux 主机端 USBLAN 自动配置。

## 目录

- [问题背景](#问题背景)
- [解决方案](#解决方案)
- [技术细节](#技术细节)
- [网络参数](#网络参数)
- [使用方法](#使用方法)
- [依赖](#依赖)
- [内核兼容性](#内核兼容性)
- [已测试平台](#已测试平台)
- [目录结构](#目录结构)
- [安装后效果](#安装后效果)
- [验证](#验证)
- [故障排除](#故障排除)

> ⚠️ **风险提示**：本项目加载非官方内核模块（`zaurus` + `cdc_acm`），虽然经过测试，但加载第三方内核模块仍有极小概率导致系统不稳定或内核崩溃。安装前请备份重要数据。卸载命令 `sudo ./motorola-usblan-setup.sh u` 可恢复系统原状。

> **开源协议**：本项目采用 [GPL-2.0](LICENSE)，驱动源码基于 Linux 内核上游 `zaurus` 和 `cdc_acm` 驱动修改。

## 问题背景

MOTOMAGX 手机通过 USB 连接电脑时，使用私有 BLAN (Belcarra USB LAN) 协议（伪装成 Zaurus MDLM）实现网络连接。在 Linux 主机端存在两个障碍：

1. **cdc_acm 抢占 MDLM 接口**：在 Modem&Tools 模式 (PID 6425) 下，cdc_acm 驱动会匹配所有 ACM 接口，也可能抢占 MDLM (BLAN) 接口，导致 zaurus 驱动无法绑定
2. **手机端 IP 需要下发**：手机端 IP 不是硬编码的，需要 Host 端通过 Belcarra Vendor Request 下发。上游 zaurus 驱动不发送 Vendor Request

## 解决方案

### DKMS 修改版 cdc_acm 驱动

编译修改版 `cdc_acm` 内核模块。在 Modem&Tools 模式 (PID 6425) 下，修改版 cdc_acm 保留对 ACM 接口的绑定（串口/modem 功能正常），MDLM 接口 (subclass=0a) 通过 udev 规则从 cdc_acm unbind 后 bind 到 zaurus 驱动，实现 USBLAN 功能。

- 模块安装在 `/lib/modules/$(uname -r)/updates/dkms/`，depmod 优先级高于系统默认
- 内核升级后 DKMS 自动重新编译

### DKMS 修改版 zaurus 驱动

添加 `22b8:6424`（Modem 模式）、`22b8:6425`（Modem&Tools 模式）和 `22b8:6027`（EZX 平台）的 MDLM 设备条目，使 zaurus 驱动能自动绑定 BLAN 网络接口。

**Belcarra Vendor Request 异步自动下发**：修改版 zaurus 驱动在 bind 成功后，会立即将配置任务压入内核异步工作队列（`delayed_work`），随后瞬间返回以防止阻塞主机的 USB 总线枚举。在后台延时队列中，自动通过 USB 控制传输向手机端发送完整的 Belcarra Vendor Request 握手序列（SETIP + SETMSK + SETROUTER + PING，并根据手机硬件状态机包含必要的延时重传），配置手机端 `usbl0` 接口的 IP 地址。MOTOMAGX (6424/6425) 和 EZX (6027) 设备均支持。全程零阻塞，即插即用。

IP 地址可通过模块参数自定义（必须是合法 IPv4 点分地址；非法值会被驱动拒绝——仅跳过 Belcarra 配置并记日志，网口本身保持可用）：
```
modprobe zaurus device_ip=192.168.16.2 host_ip=192.168.16.1 subnet_mask=255.255.255.248
```

### 自动化配置

- **纯异步事件驱动 (udev + systemd)**：彻底抛弃了低效的 Shell 轮询（`sleep` 等待）。通过 udev 的 `add|move` 事件精准捕获网口创建与重命名（`.link` 固定名、内核插拔均可触发），原生触发 systemd 模板服务，实现毫秒级的无缝 IP 自动配置
- **网口固定命名 usb0**：安装时写入 `/etc/systemd/network/89-motomagx-usblan.link`，按 `Driver=zaurus` 把网口固定重命名为 `usb0`。predictable-naming 环境（Arch/Omarchy 等，内核名形如 `enp194s0f3u2`）与 `net.ifnames=0` 环境（内核名即 `usb0`）由此统一；NM 屏蔽名单与脚本检测均以 `usb0` 优先，`enp*`/`enx*` 模式仅作 `.link` 未命中时的兜底
- **modules-load.d**：确保 zaurus 和 cdc_acm 在系统启动时自动加载
- **modprobe softdep**：确保 zaurus 与 cdc_acm 加载顺序正确
- **NetworkManager 屏蔽**：防止 NM 抢占接口

## 技术细节

### BLAN 协议

MOTOMAGX 手机使用 Belcarra USB LAN (BLAN) 协议，伪装成 CDC MDLM 子类：

- **接口类**：`0x02` (COMMUNICATIONS_INTERFACE_CLASS)
- **接口子类**：`0x0a` (COMMUNICATIONS_MDLM_SUBCLASS)
- **接口协议**：`0x00` (NO_PROTOCOL)
- **接口描述**：`Belcarra USBLAN - MDLM/BLAN`
- **BLAN GUID**：`74f03dbd-1ec1-4470-a367-7134c9f54337`
- **设备端网络接口名**：`usbl0`（定义在手机内核 `otg-node.h` 中）

### IP 地址配置机制

手机端（USB Device/Gadget 侧）的 IP 地址**不是硬编码的**，需要由 Host 端通过 Belcarra Vendor Request 下发：

| Vendor Request | 值 | 功能 |
|----------------|-----|------|
| `BELCARRA_SETIP` | 0x05 | 设置设备端 IP 地址 |
| `BELCARRA_SETMSK` | 0x06 | 设置网络掩码 |
| `BELCARRA_SETROUTER` | 0x07 | 设置路由器（网关）IP |
| `BELCARRA_SETDNS` | 0x08 | 设置 DNS 服务器 |
| `BELCARRA_PING` | 0x09 | Ping（触发通知） |

**手机端处理流程**（Device 侧内核 `net-fd.c`）：

1. Device（手机）侧 `net_fd_device_request()` 接收 Vendor Request 并存储到全局变量
2. SETIP、SETMSK、SETROUTER 三个值均设置且网络已配置时，触发 `net_os_config()` → `config_bh()`
3. `network_attach()` 通过内核 ioctl 配置 `usbl0` 接口并 UP

**Host 端实现**：

修改版 `zaurus` 驱动在 bind 成功后，自动通过 `usb_control_msg()` 发送 Belcarra Vendor Request，配置手机端 IP 地址。上游内核的 `zaurus` 驱动不发送 Vendor Request，手机内核中的 `usblan.c`（Motorola 私有驱动，默认 IP: Host=`172.16.0.5`, Client=`172.16.0.6`）从未进入上游内核。

**Vendor Request 协议格式**（通过实际探测确认）：

| 字段 | 值 | 说明 |
|------|-----|------|
| bRequestType | 0x40 | OUT \| VENDOR \| DEVICE |
| bRequest | 0x05/0x06/0x07/0x09 | SETIP/SETMSK/SETROUTER/PING |
| wValue | (IP[0]<<8)\|IP[1] | IP 地址高 16 位 |
| wIndex | (IP[2]<<8)\|IP[3] | IP 地址低 16 位 |
| wLength | 0 | 无 data phase |

例：IP `192.168.16.2` → wValue=0xC0A8, wIndex=0x1002

**工作流**：手机 USB 插入 → zaurus 绑定 MDLM 接口 → 自动发送 Vendor Request 配置手机端 IP → udev 配置主机端 IP → 连接就绪。全程自动，无需 Windows。

### USB Product ID

| PID | 模式 | 接口配置 | 备注 |
|-----|------|----------|------|
| 0x6424 | Modem (BLAN only) | 1 个 MDLM 接口 (subclass=0a) | high-speed 枚举 |
| 0x6425 | Modem&Tools (ACM+BLAN) | 2 个 ACM 接口 + 1 个 MDLM 接口 | full-speed 枚举 |
| 0x6426 | Storage | 1 个 Mass Storage 接口 (Bulk-Only) | 标准 U 盘模式，非 USBLAN |
| 0x6027 | EZX (BLAN only) | 1 个 MDLM 接口 (subclass=0a) | EZX 平台设备 |

Vendor ID: `0x22b8` (Motorola)

> **提示**：6424 和 6425 模式均实测可用。6425 模式额外提供 ACM 串口（modem/AT 命令），6424 模式仅提供 BLAN 网络接口。


## 网络参数

### MOTOMAGX (V8, Z6, E8, ZN5 等 — PID 6424/6425)

| 参数 | 值 | 说明 |
|------|-----|------|
| 手机 IP | 192.168.16.2 | 由修改版 zaurus 驱动通过 Belcarra Vendor Request 自动下发 |
| 电脑 IP | 192.168.16.1 | 主机端自动配置 |
| 子网掩码 | /29 (255.255.255.248) | 8 个 IP 的小网段 |

### EZX (A1200, E6, ROKR E6 等 — PID 6027)

| 参数 | 值 | 说明 |
|------|-----|------|
| 手机 IP | 192.168.1.2 | 手机固件硬编码，无法通过 Vendor Request 更改 |
| 电脑 IP | 192.168.1.1 | 主机端自动检测 PID 后配置 |
| 子网掩码 | /24 (255.255.255.0) | |

> **注**：EZX (6027) 手机端 IP 的来源存在矛盾描述——本表写“固件硬编码，无法通过 Vendor Request 更改”，而驱动注释（zaurus.c 的 EZX 段）写“EZX 需要 Vendor Request 下发”。该机型未实测，暂按本表保守对待；持实机者验证后修订。

> **提示**：安装脚本会自动检测连接的设备类型 (PID)，无需手动区分。

## 使用方法

```bash
# 安装持久化配置（重装系统后执行一次即可）
sudo ./motorola-usblan-setup.sh i

# 检查状态
./motorola-usblan-setup.sh s

# 手动配置（如果 systemd 没有自动执行）
sudo ./motorola-usblan-setup.sh c

# 卸载所有配置，恢复系统原状
sudo ./motorola-usblan-setup.sh u
```

短命令也支持：`i` = install, `u` = uninstall, `s` = status, `c` = connect

> 未启用 sudo 的系统（如 Omarchy）可用 `pkexec ./motorola-usblan-setup.sh i` 运行（图形授权弹窗）。

## 依赖

Debian/Ubuntu/Mint:

```bash
sudo apt install dkms build-essential linux-headers-$(uname -r)
```

Arch 系（Omarchy、CachyOS 等）:

```bash
sudo pacman -S dkms base-devel
```
内核头文件随内核包自带（`/lib/modules/$(uname -r)/build` 存在即可编译）。

Fedora / RHEL / Rocky / AlmaLinux:

```bash
sudo dnf install dkms kernel-devel gcc make
```

openSUSE / SUSE Linux Enterprise:

```bash
sudo zypper install dkms kernel-devel gcc make
```

> **NixOS**：本项目依赖 DKMS（写入 `/usr/src`），NixOS 的不可变文件系统不兼容。如需在 NixOS 上使用，请参考 [NixOS Wiki: DKMS](https://nixos.wiki/wiki/DKMS) 手动配置。

## 内核兼容性

安装脚本会自动检测内核版本，选择最佳方案：

| 内核版本 | zaurus 驱动 | cdc_acm 驱动 | 6424/6027 模式 | 6425 模式 |
|---------|------------|-------------|--------------|----------|
| **≥ 6.6** | ✅ DKMS 安装 | ✅ DKMS 安装 | ✅ 即插即用 | ✅ 即插即用 |
| **2.6.22 ~ 6.5** | ✅ DKMS 安装 | ⏭ 跳过（用 udev 替代） | ✅ 即插即用 | ✅ udev unbind/bind |

- **zaurus 驱动**（核心）：使用的内核 API (`delayed_work`, `kzalloc`, `usb_control_msg`) 自 Linux 2.6.22 (2007) 起即稳定存在，兼容所有主流发行版
- **cdc-acm 驱动**（辅助）：从当前内核源码复制，使用了 `kzalloc_obj()` 等 6.6+ API。安装脚本在旧内核上会自动跳过，改用 udev `unbind/bind` 方案处理 6425 模式的 MDLM 接口抢占问题，功能完全等价

## 已测试平台

| 发行版 | 内核 | 6424 模式 | 6425 模式 | 实测时间 |
|-------|------|----------|----------|---------|
| Ubuntu 26.04 LTS | 7.0.0-30 | ✅ 连通 | ✅ 连通 | — |
| Omarchy 4.5（Arch 系） | 7.2.8-9-omarchy | ✅ 连通 | ✅ 连通 | 2026-10 |
| Pop!_OS 26.04 LTS x86_64 | 7.2.15-76070215-generic | ✅ 连通 | ✅ 连通 | 2026-12 |

> ⚠️ 其他发行版（Fedora、openSUSE、Debian 等）**均未实测**。依赖安装命令与内核兼容性检查已适配，但安装流程与运行效果未经实际验证。欢迎测试者反馈。

## 目录结构

```
motorola-usblan-linux/
├── LICENSE                                 # GPL-2.0 全文（与内核驱动一致）
├── motorola-usblan-setup.sh             # 一键安装/卸载脚本
└── dkms/
    ├── cdc-acm-motomagx/                # 仅内核 ≥ 6.6 时安装
    │   ├── dkms.conf                     # DKMS 配置
    │   └── 1.0.0/
    │       ├── Makefile                  # 构建文件
    │       ├── cdc-acm.c                 # 修改版 cdc_acm 源码
    │       └── cdc-acm.h                 # 头文件
    └── zaurus-motomagx/                 # 核心驱动，兼容 2.6.22+
        ├── dkms.conf                     # DKMS 配置
        └── 1.0.0/
            ├── Makefile                  # 构建文件
            └── zaurus.c                  # 修改版 zaurus 源码
```

## 安装后效果

- MOTOMAGX/EZX 手机 USB 插入后 zaurus 自动绑定 BLAN (MDLM) 接口
- 手机端 IP 地址由 zaurus 驱动通过 Belcarra Vendor Request 异步下发
- 主机端 IP 地址根据设备类型 (PID) 自动配置
- 全程自动，无需 Windows，即插即用
- 主机网口固定命名为 usb0（systemd .link，NM 屏蔽同步生效）
- 重启、内核升级后仍然有效

SecureBoot 已开启的系统：DKMS 模块需签名。DKMS 通常会在安装时生成 MOK 证书，导入后重启在蓝色 MOK 界面确认注册：

```bash
mokutil --import /var/lib/dkms/mok.pub
```

（或临时关闭 Secure Boot 完成安装）

## 验证

```bash
# 状态查看（应显示 usb0 + 192.168.16.1/29 等主机端配置）
./motorola-usblan-setup.sh s

# MOTOMAGX (V8, Z6, E8 等)
telnet 192.168.16.2

# EZX (A1200, E6 等)
telnet 192.168.1.2
```

三个平台均为实测：2026-10（Omarchy，内核 `7.2.8-9-omarchy`）、2026-12（Pop!_OS 26.04，内核 `7.2.15-76070215-generic`）、Ubuntu 26.04 LTS（内核 `7.0.0-30`）。6424 与 6425 模式均即插即用，`ping`/`telnet` 全程连通。

## 故障排除

### DKMS 编译失败

**症状**：安装时 `dkms install` 报错，模块未安装。

**原因**：内核头文件缺失或版本不匹配。

**解决**：
```bash
# 确认头文件存在
ls /lib/modules/$(uname -r)/build

# 安装头文件
sudo apt install linux-headers-$(uname -r)    # Debian/Ubuntu
sudo pacman -S linux-headers                 # Arch
sudo dnf install kernel-devel                 # Fedora
sudo zypper install kernel-devel             # openSUSE
```

### 模块加载失败 / Secure Boot 拒绝加载

**症状**：`modprobe zaurus` 报 `Operation not permitted` 或模块加载后 `dmesg` 显示 `Required key not available`。

**原因**：Secure Boot 启用时，DKMS 模块需要签名才能加载。

**解决**：
```bash
# 检查 Secure Boot 状态
mokutil --sb-state

# 导入 DKMS 生成的 MOK 证书
sudo mokutil --import /var/lib/dkms/mok.pub
# 重启后在蓝色 MOK 界面确认注册

# 或临时关闭 Secure Boot 完成安装
```

### IP 不通 / ping 手机无响应

**症状**：主机端 IP 已配（`192.168.16.1`），但 `ping 192.168.16.2` 无响应。

**原因**：手机端 `usbl0` 接口未配 IP 或 Vendor Request 未成功下发。

**解决**：
```bash
# 确认手机端 IP 是否已下发
journalctl -k | grep -i belcarra

# 如果日志显示 STALL 重试，说明手机端 Gadget 驱动未就绪
# 重新插拔 USB 线重试

# 确认手机端接口状态
ping 192.168.16.2
```

### NetworkManager 抢占接口

**症状**：插入手机后 NM 自动接管 `usb0` 接口，导致 IP 冲突。

**原因**：NM 配置未生效或 NM 版本较旧不支持 `conf.d`。

**解决**：
```bash
# 确认 NM 屏蔽配置存在
cat /etc/NetworkManager/conf.d/99-motorola-usblan-unmanaged.conf

# 重载 NM 配置
sudo nmcli general reload

# 手动屏蔽
nmcli device set usb0 managed no
```

### 手机反复断连

**症状**：USB 连接不稳定，接口反复注册/注销。

**原因**：
- 0x6425（Modem & Tools）模式以 full-speed 枚举，USB 速度低易断连
- USB 线材质量差

**解决**：
- 优先使用 **Tools Mode（0x6424）**，high-speed 枚举更稳定
- 更换质量好的 USB 线

### 卸载后残留

**症状**：卸载后仍有文件残留。

**解决**：
```bash
sudo ./motorola-usblan-setup.sh u
# 检查残留
ls /etc/udev/rules.d/51-motorola-usblan.rules \
   /etc/systemd/system/motorola-usblan@.service \
   /etc/NetworkManager/conf.d/99-motorola-usblan-unmanaged.conf \
   /etc/systemd/network/89-motomagx-usblan.link 2>/dev/null
```
