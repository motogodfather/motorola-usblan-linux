#!/usr/bin/env bash
# =============================================================================
#  Motorola MOTOMAGX USBLAN 一键安装/卸载脚本
# =============================================================================
#
#  适用机型: Motorola MOTOMAGX 平台及 EZX 平台 (第三代)
#    MOTOMAGX: RAZR² V8, RIZR Z6, RIZR Z6W, PEBL U9
#              ZINE ZN5, ROKR E8, ROKR EM30, ROKR EM35
#              VE66, VA76r Tundra, AURA R1
#    EZX:      ROKR E6/E6e/E6tv, MING A1200/A1200i/A1200e/A1200r/A1200w, A1600
#
#  技术背景:
#    MOTOMAGX 手机基于 Linux 2.6.10 内核，使用 OTG Gadget 框架实现 USB 功能。
#    其 USBLAN 模式采用私有 BLAN 协议（伪装成 Zaurus MDLM）。
#
#    手机端内核源码关键文件:
#      drivers/otg/functions/network/blan-if.c  - BLAN 接口驱动, USB 描述符
#      drivers/otg/functions/network/net-fd.c   - Network Function Driver, Vendor Request 处理
#      drivers/otg/functions/network/net-l24-os.c - OS 层, 网络设备注册, 自动IP配置
#      drivers/otg/functions/network/network.h  - 结构体, 常量, Vendor Request 定义
#      drivers/otg/public/otg-node.h            - NET_DEV_NAME = "usbl0"
#      drivers/usb/usblan/usblan.c              - USB Host 端 usblan 驱动
#
#    手机默认以 Modem 模式 (PID 6424) 枚举，只有一个 MDLM 接口 (subclass=0A)。
#    cdc_acm 不匹配 subclass=0A，不会抢占。zaurus 直接绑定即可。
#
#    若切换到 Modem&Tools 模式 (PID 6425)，有 3 个接口 (2 ACM + 1 MDLM)，
#    cdc_acm 会匹配 ACM 接口（保留串口/modem 功能）。MDLM 接口 (subclass=0a)
#    通过 udev 规则从 cdc_acm unbind 后 bind 到 zaurus，实现 USBLAN 功能。
#
#    手机端 IP 地址由修改版 zaurus 驱动通过 Belcarra Vendor Request 自动下发:
#      BELCARRA_SETIP (0x05)     - 设置设备端 IP 地址
#      BELCARRA_SETMSK (0x06)    - 设置网络掩码
#      BELCARRA_SETROUTER (0x07) - 设置路由器（网关）IP
#      BELCARRA_PING (0x09)      - 触发设备端应用配置
#    三个值均设置后 PING 触发 net_os_config() -> config_bh() -> network_attach()
#    通过内核 ioctl 配置 usbl0 接口并 UP。
#    无需先在 Windows 中配置，纯 Linux 环境即可即插即用。
#
#  DKMS 方案:
#    1) 修改版 zaurus: 添加 22b8:6424 的 MDLM 条目，使 6424 模式自动绑定
#    2) 修改版 cdc_acm: 保留 ACM 接口绑定，MDLM 接口由 udev unbind/bind 处理
#    内核升级后 DKMS 自动重新编译。
#
#  命令:
#    i / install      安装所有持久化配置（重装系统后执行一次即可）
#    u / uninstall    卸载所有配置，恢复系统原状
#    s / status       检查当前安装状态（无需 root）
#    c / connect      临时连接（不写任何文件，重启后失效）
#
# =============================================================================

set -euo pipefail

# =============================================================================
# 配置参数
# =============================================================================

VENDOR_ID="22b8"
PRODUCT_ID_TOOLS="6424"
PRODUCT_ID_MODEM_TOOLS="6425"
PRODUCT_ID_EZX="6027"

# 网络参数
# MOTOMAGX (6424/6425): 手机端 IP 由 zaurus 驱动通过 Belcarra Vendor Request 下发
PHONE_IP="192.168.16.2"
PC_IP="192.168.16.1"
SUBNET_MASK="29"

# EZX (6027): 手机端固件硬编码为 192.168.1.2，无法通过 Vendor Request 更改
EZX_PHONE_IP="192.168.1.2"
EZX_PC_IP="192.168.1.1"
EZX_SUBNET_MASK="24"

# DKMS 模块名和版本
DKMS_CDC_ACM="cdc-acm-motomagx"
DKMS_ZAURUS="zaurus-motomagx"
DKMS_VERSION="1.0.0"

# =============================================================================
# 文件路径
# =============================================================================

UDEV_RULES="/etc/udev/rules.d/51-motorola-usblan.rules"
SYSTEMD_SERVICE="/etc/systemd/system/motorola-usblan@.service"
NM_CONF="/etc/NetworkManager/conf.d/99-motorola-usblan-unmanaged.conf"
MODPROBE_CONF="/etc/modprobe.d/motorola-usblan.conf"
MODULES_LOAD_CONF="/etc/modules-load.d/motorola-usblan.conf"

# DKMS 源码目录（相对于本脚本）
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# =============================================================================
# 颜色输出
# =============================================================================

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

info()  { echo -e "${BLUE}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[FAIL]${NC} $*"; }

# =============================================================================
# 前置检查
# =============================================================================

check_root() {
    if [[ $EUID -ne 0 ]]; then
        error "此操作需要 root 权限，请使用 sudo 运行"
        exit 1
    fi
}

check_deps() {
    local missing=()
    for cmd in modprobe ip udevadm systemctl dkms make; do
        if ! command -v "$cmd" &>/dev/null; then
            missing+=("$cmd")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        error "缺少依赖: ${missing[*]}"
        # 自动检测包管理器，给出对应安装命令
        if command -v apt-get &>/dev/null; then
            info "安装命令: sudo apt install kmod iproute2 udev systemd dkms build-essential linux-headers-$(uname -r)"
        elif command -v dnf &>/dev/null; then
            info "安装命令: sudo dnf install kmod iproute2 systemd dkms kernel-devel gcc make"
        elif command -v zypper &>/dev/null; then
            info "安装命令: sudo zypper install kmod iproute2 systemd dkms kernel-devel gcc make"
        elif command -v pacman &>/dev/null; then
            info "安装命令: sudo pacman -S kmod iproute2 systemd dkms base-devel"
        else
            info "请手动安装: dkms, make, gcc, 内核头文件 (/lib/modules/$(uname -r)/build)"
        fi
        exit 1
    fi

    # 检查内核头文件
    if [[ ! -d "/lib/modules/$(uname -r)/build" ]]; then
        error "内核头文件缺失: /lib/modules/$(uname -r)/build"
        if command -v apt-get &>/dev/null; then
            info "安装命令: sudo apt install linux-headers-$(uname -r)"
        elif command -v dnf &>/dev/null; then
            info "安装命令: sudo dnf install kernel-devel-$(uname -r)"
        elif command -v zypper &>/dev/null; then
            info "安装命令: sudo zypper install kernel-devel"
        elif command -v pacman &>/dev/null; then
            info "Arch 系内核头文件随内核包自带，确认内核已安装"
        fi
        exit 1
    fi
}

# 检查 Secure Boot 状态
check_secureboot() {
    if command -v mokutil &>/dev/null; then
        local sb_state
        sb_state=$(mokutil --sb-state 2>/dev/null || echo "unknown")
        if echo "$sb_state" | grep -qi "enabled"; then
            warn "Secure Boot 已启用 — DKMS 模块需签名才能加载"
            info "安装后请导入 MOK 证书: sudo mokutil --import /var/lib/dkms/mok.pub"
            info "重启后在蓝色 MOK 界面确认注册，或临时关闭 Secure Boot 完成安装"
        fi
    fi
}

# 检查内核版本是否 >= 指定版本
# 用法: kernel_version_ge 6 6  (检查是否 >= 6.6)
kernel_version_ge() {
    local req_major=$1 req_minor=$2
    local kver
    kver=$(uname -r)
    local major minor
    major=$(echo "$kver" | cut -d. -f1)
    minor=$(echo "$kver" | cut -d. -f2)
    if [[ $major -gt $req_major ]] || [[ $major -eq $req_major && $minor -ge $req_minor ]]; then
        return 0
    fi
    return 1
}

# =============================================================================
# DKMS 通用函数
# =============================================================================

install_dkms_module() {
    local module_name="$1"
    local src_dir="${SCRIPT_DIR}/dkms/${module_name}"

    if [[ ! -d "$src_dir" ]]; then
        error "DKMS 源码目录不存在: $src_dir"
        exit 1
    fi

    local src="/usr/src/${module_name}-${DKMS_VERSION}"
    if [[ -d "$src" ]]; then
        warn "DKMS 源码已存在，重新安装"
        dkms remove "$module_name/$DKMS_VERSION" --all 2>/dev/null || true
        rm -rf "$src"
    fi

    mkdir -p "$src"
    cp "${src_dir}/dkms.conf" "$src/"
    cp "${src_dir}/${DKMS_VERSION}/"*.c "${src_dir}/${DKMS_VERSION}/"*.h "$src/" 2>/dev/null || true
    cp "${src_dir}/${DKMS_VERSION}/Makefile" "$src/"

    dkms add "$module_name/$DKMS_VERSION" 2>/dev/null || true

    if dkms install "$module_name/$DKMS_VERSION" --force 2>&1; then
        ok "DKMS 模块 $module_name 编译安装成功"
    else
        error "DKMS 模块 $module_name 编译失败"
        info "尝试手动编译: cd $src && make && sudo make install"
        exit 1
    fi
}

uninstall_dkms_module() {
    local module_name="$1"
    info "移除 DKMS 模块 $module_name"
    dkms remove "$module_name/$DKMS_VERSION" --all 2>/dev/null || true
    rm -rf "/usr/src/${module_name}-${DKMS_VERSION}"
    ok "DKMS 模块 $module_name 已移除"
}

# =============================================================================
# 安装函数
# =============================================================================

install_dkms() {
    info "安装 DKMS 修改版驱动"

    # 1) 修改版 zaurus: 添加 22b8:6424 的 MDLM 条目
    install_dkms_module "$DKMS_ZAURUS"

    # 2) 修改版 cdc_acm: 仅在内核 >= 6.6 时安装（使用了 kzalloc_obj 等新 API）
    #    旧内核完全依赖 udev unbind/bind 方案处理 6425 模式，功能等价
    if kernel_version_ge 6 6; then
        install_dkms_module "$DKMS_CDC_ACM"
    else
        warn "内核 $(uname -r) < 6.6，跳过 cdc-acm-motomagx（使用 udev 方案替代）"
    fi

    # depmod 已在 DKMS 安装中运行，修改版模块优先级高于系统默认
    # 需要确保修改版模块已加载（替换可能已加载的原版）
    # 步骤：
    # 1. 先 unbind 所有 zaurus 管理的接口（包括非 Motorola 的）
    # 2. 卸载 zaurus 和 cdc_ether（cdc_ether 依赖 zaurus）
    # 3. 卸载 cdc_acm
    # 4. 加载修改版 zaurus 和 cdc_acm
    # 5. 对已插入的 Motorola 设备重新 bind

    # Unbind all interfaces from zaurus
    local zaurus_ifaces=()
    if [ -d /sys/bus/usb/drivers/zaurus ]; then
        for iface in /sys/bus/usb/drivers/zaurus/*/; do
            [ -d "$iface" ] || continue
            zaurus_ifaces+=("$(basename "$iface")")
            echo "$(basename "$iface")" > /sys/bus/usb/drivers/zaurus/unbind 2>/dev/null || true
        done
    fi

    # Unload drivers (cdc_ether uses zaurus, must unload first)
    modprobe -r cdc_ether 2>/dev/null || true
    modprobe -r zaurus 2>/dev/null || true
    if kernel_version_ge 6 6; then
        modprobe -r cdc_acm 2>/dev/null || true
    fi

    # Load modified drivers
    modprobe zaurus 2>/dev/null || true
    if kernel_version_ge 6 6; then
        modprobe cdc_acm 2>/dev/null || true
    fi

    # 对已插入的 Motorola 设备触发 re-probe
    # （设备在 zaurus 加载前插入，内核不会自动 re-probe）
    bind_mdlm_to_zaurus

    # IP配置现在通过 systemd 异步处理
}

install_udev_rules() {
    info "创建 udev 规则 ($UDEV_RULES)"

    cat > "$UDEV_RULES" <<EOF
# Motorola MOTOMAGX USBLAN 自动配置
# 适用机型: V8, Z6, Z6W, U9, ZN5, E8, EM30, EM35, VE66, Tundra, R1
#           E6, E6e, E6tv, A1200, A1200i, A1200e, A1200r, A1200w, A1600
# 6424 (Modem) 和 6425 (Modem&Tools) 模式均支持
# 6425 模式下 cdc_acm 绑定 ACM 接口 (串口功能保留)，
# zaurus 绑定 MDLM 接口 (USBLAN 功能)

# 1. 6425 设备添加时：触发后台服务绑定 MDLM 接口
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="${VENDOR_ID}", \\
  ATTR{idProduct}=="${PRODUCT_ID_MODEM_TOOLS}", \\
  RUN+="/usr/bin/systemctl restart motorola-usblan.service"

# 2. 6424 设备添加时：触发后台服务绑定 MDLM 接口
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="${VENDOR_ID}", \\
  ATTR{idProduct}=="${PRODUCT_ID_TOOLS}", \\
  RUN+="/usr/bin/systemctl restart motorola-usblan.service"

# 3. 6027 (EZX) 设备添加时：zaurus 会直接绑定，无需 unbind cdc_acm
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="${VENDOR_ID}", \\
  ATTR{idProduct}=="${PRODUCT_ID_EZX}", \\
  RUN+="/usr/bin/systemctl restart motorola-usblan.service"

# 4. zaurus 创建网络接口时：触发 systemd 自动配置 IP
ACTION=="add|move", SUBSYSTEM=="net", ATTRS{idVendor}=="${VENDOR_ID}", TAG+="systemd", ENV{SYSTEMD_WANTS}="motorola-usblan@\$name.service"
EOF
    ok "udev 规则已创建"
}

install_systemd_service() {
    info "创建 systemd 服务"

    # 创建设备绑定辅助脚本（启动时和 udev 均可调用）
    # 确保 Motorola MDLM 接口绑定到 zaurus，并配置主机端 IP
    local setup_helper="/usr/local/bin/motorola-usblan-setup-iface.sh"
    cat > "$setup_helper" <<SETUPHELPER
#!/bin/sh
# Motorola MOTOMAGX USBLAN: 确保 MDLM 接口绑定 zaurus
# 用法: motorola-usblan-setup-iface.sh

# 给内核一点时间枚举出所有的 USB 接口以及完成默认驱动（如 cdc_acm）的加载
sleep 1

# 1. 对所有 Motorola 设备的 MDLM 接口，确保绑定到 zaurus
for dev in /sys/bus/usb/devices/*/; do
    vid=\$(cat "\${dev}idVendor" 2>/dev/null) || continue
    pid=\$(cat "\${dev}idProduct" 2>/dev/null) || continue
    [ "\$vid" = "${VENDOR_ID}" ] || continue
    [ "\$pid" = "${PRODUCT_ID_TOOLS}" ] || [ "\$pid" = "${PRODUCT_ID_MODEM_TOOLS}" ] || continue
    devname=\$(basename "\$dev")
    for iface in "\${dev}\${devname}:"*; do
        [ -f "\${iface}/bInterfaceSubClass" ] || continue
        sub=\$(cat "\${iface}/bInterfaceSubClass" 2>/dev/null) || true
        [ "\$sub" = "0a" ] || continue
        ifacename=\$(basename "\$iface")
        drv=\$(readlink "\${iface}driver" 2>/dev/null)
        drv=\$(basename "\$drv" 2>/dev/null) || true
        if [ "\$drv" = "cdc_acm" ]; then
            # unbind from cdc_acm, then bind to zaurus
            echo "\$ifacename" > /sys/bus/usb/drivers/cdc_acm/unbind 2>/dev/null || true
            sleep 0.5
            echo "\$ifacename" > /sys/bus/usb/drivers/zaurus/bind 2>/dev/null || true
        elif [ -z "\$drv" ] || [ "\$drv" = "none" ]; then
            # no driver, bind to zaurus
            echo "\$ifacename" > /sys/bus/usb/drivers/zaurus/bind 2>/dev/null || true
        fi
    done
done

# IP 配置已移至 systemd 模板服务异步处理
SETUPHELPER
    chmod 755 "$setup_helper"

    # 创建启动时运行的服务：确保已连接设备被正确绑定
    local service_file="/etc/systemd/system/motorola-usblan.service"
    cat > "$service_file" <<EOF
[Unit]
Description=Motorola MOTOMAGX USBLAN Setup
After=systemd-modules-load.service network.target
Wants=systemd-modules-load.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/motorola-usblan-setup-iface.sh

[Install]
WantedBy=multi-user.target
EOF

    # 创建 IP 配置脚本（自动检测设备 PID，EZX 和 MOTOMAGX 使用不同 IP）
    local ip_helper="/usr/local/bin/motorola-usblan-ip-config.sh"
    cat > "$ip_helper" <<'IPHELPER'
#!/bin/sh
# Motorola USBLAN: 根据设备 PID 自动配置主机端 IP
# 用法: motorola-usblan-ip-config.sh <interface-name>
IFACE="$1"
[ -z "$IFACE" ] && exit 1

# 通过 sysfs 读取 USB PID
PID=$(cat "/sys/class/net/${IFACE}/device/../idProduct" 2>/dev/null)

case "$PID" in
    6027)
        # EZX (A1200/E6 等): 手机固件硬编码 IP 为 192.168.1.2
        /sbin/ip addr add 192.168.1.1/24 dev "$IFACE" 2>/dev/null || true
        ;;
    *)
        # MOTOMAGX (V8/Z6 等): 手机 IP 由驱动 Vendor Request 下发为 192.168.16.2
        /sbin/ip addr add 192.168.16.1/29 dev "$IFACE" 2>/dev/null || true
        ;;
esac
IPHELPER
    chmod 755 "$ip_helper"

    # 创建 udev 触发的模板服务
    cat > "$SYSTEMD_SERVICE" <<EOF
[Unit]
Description=Motorola USBLAN IP Config for %I
BindsTo=sys-subsystem-net-devices-%i.device
After=sys-subsystem-net-devices-%i.device

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/sbin/ip addr flush dev %I
ExecStart=/sbin/ip link set %I up
ExecStartPost=/usr/local/bin/motorola-usblan-ip-config.sh %I
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable motorola-usblan.service 2>/dev/null || true
    ok "systemd 服务已创建"
}

install_modprobe_conf() {
    info "创建 modprobe 配置"
    cat > "$MODPROBE_CONF" <<'EOF'
# Motorola MOTOMAGX USBLAN: 确保 zaurus 与 cdc_acm 同时加载
softdep cdc_acm pre: zaurus
EOF
    ok "modprobe 配置已创建"
}

install_modules_load() {
    info "创建 modules-load 配置 ($MODULES_LOAD_CONF)"
    # 确保 zaurus 和 cdc_acm 在启动时自动加载
    # softdep 只在 cdc_acm 被加载时才先加载 zaurus，不触发加载
    # modules-load.d 确保 systemd-modules-load 服务在启动时加载模块
    cat > "$MODULES_LOAD_CONF" <<'EOF'
# Motorola MOTOMAGX USBLAN: 启动时自动加载修改版驱动
zaurus
cdc_acm
EOF
    ok "modules-load 配置已创建"
}

install_nm_conf() {
    info "创建 NetworkManager 屏蔽配置 ($NM_CONF)"
    mkdir -p /etc/NetworkManager/conf.d
    cat > "$NM_CONF" <<'EOF'
[keyfile]
unmanaged-devices=interface-name:usb0;interface-name:enp*s*f*u*;interface-name:enx*u*
EOF
    ok "NetworkManager 屏蔽配置已创建"
}

install_link_file() {
    local link_file="/etc/systemd/network/89-motomagx-usblan.link"
    info "创建网口固定命名配置 ($link_file)"
    mkdir -p /etc/systemd/network
    cat > "$link_file" <<'EOF'
# Motorola MOTOMAGX USBLAN: 把 zaurus 绑定的网口固定命名为 usb0。
# predictable-naming 环境（如 Arch/Omarchy）下内核名是 enp*s*f*u*/enx*u*，
# net.ifnames=0 环境下本来就是 usb0 —— 统一固定为 usb0，脚本与文档不再依赖环境。
[Match]
Driver=zaurus

[Link]
Name=usb0
EOF
    ok "网口将固定命名为 usb0（已插设备需重新插拔一次生效）"
}

# 只重载 NetworkManager 配置，不整体重启服务（重启会造成 WiFi/VPN 短暂断流）
reload_configs() {
    info "重载所有配置..."
    systemctl daemon-reload
    udevadm control --reload-rules
    if nmcli general reload 2>/dev/null; then
        ok "NetworkManager 配置已重载 (nmcli general reload)"
    else
        warn "nmcli 不可用，回退: 重启 NetworkManager"
        systemctl try-restart NetworkManager 2>/dev/null || true
    fi
    depmod -a
    modprobe zaurus 2>/dev/null || true
    ok "配置已重载"
}

# =============================================================================
# 卸载函数
# =============================================================================

uninstall_dkms() {
    uninstall_dkms_module "$DKMS_ZAURUS"
    # cdc-acm-motomagx 可能未安装（旧内核跳过），uninstall_dkms_module 内部已处理
    uninstall_dkms_module "$DKMS_CDC_ACM"

    # 重新加载原版驱动
    modprobe -r zaurus 2>/dev/null || true
    modprobe -r cdc_acm 2>/dev/null || true
    modprobe zaurus 2>/dev/null || true
    modprobe cdc_acm 2>/dev/null || true
}

uninstall_udev_rules() {
    info "移除 udev 规则"
    rm -f "$UDEV_RULES" 2>/dev/null && ok "已移除" || warn "不存在"
    rm -f /usr/local/bin/motorola-usblan-setup-iface.sh 2>/dev/null || true
    rm -f /usr/local/bin/motorola-usblan-ip-config.sh 2>/dev/null || true
    rm -f /etc/udev/rules.d/50-motorola-cdc-acm-remove-id.rules 2>/dev/null || true
    rm -f /etc/udev/rules.d/50-motorola-modeswitch.rules 2>/dev/null || true
}

uninstall_systemd_service() {
    info "停止并移除 systemd 服务"
    systemctl disable motorola-usblan.service 2>/dev/null || true
    systemctl stop 'motorola-usblan@*' 2>/dev/null || true
    systemctl stop motorola-usblan 2>/dev/null || true
    rm -f "$SYSTEMD_SERVICE" 2>/dev/null && ok "已移除模板服务" || warn "模板服务不存在"
    rm -f /etc/systemd/system/motorola-usblan.service 2>/dev/null && ok "已移除普通服务" || warn "普通服务不存在"
    rm -f /usr/local/bin/motorola-usblan-setup-iface.sh 2>/dev/null || true
    rm -f /usr/local/bin/motorola-usblan-ip-config.sh 2>/dev/null || true
}

uninstall_modprobe_conf() {
    info "移除 modprobe 配置"
    rm -f "$MODPROBE_CONF" 2>/dev/null && ok "已移除" || warn "不存在"
}

uninstall_modules_load() {
    info "移除 modules-load 配置"
    rm -f "$MODULES_LOAD_CONF" 2>/dev/null && ok "已移除" || warn "不存在"
}

uninstall_nm_conf() {
    info "移除 NetworkManager 屏蔽配置"
    rm -f "$NM_CONF" 2>/dev/null && ok "已移除" || warn "不存在"
}

uninstall_link_file() {
    info "移除网口固定命名配置"
    rm -f /etc/systemd/network/89-motomagx-usblan.link 2>/dev/null && ok "已移除" || warn "不存在"
}

uninstall_modeswitch_residual() {
    # Ubuntu 时代已不再使用的方案；Arch/Omarchy 无此包时整段跳过
    if ! command -v usb_modeswitch &>/dev/null; then
        info "未安装 usb_modeswitch，无需清理残留"
        return 0
    fi
    info "清理旧版 usb_modeswitch 残留"
    rm -f "/etc/usb_modeswitch.d/${VENDOR_ID}:${PRODUCT_ID_TOOLS}" 2>/dev/null || true
    # 清理 40-usb_modeswitch.rules 中的条目
    local rules="/lib/udev/rules.d/40-usb_modeswitch.rules"
    if grep -q "${VENDOR_ID}.*${PRODUCT_ID_TOOLS}" "$rules" 2>/dev/null; then
        sed -i "/${VENDOR_ID}.*${PRODUCT_ID_TOOLS}.*usb_modeswitch/d" "$rules"
    fi
    ok "已清理"
}

# =============================================================================
# 公共绑定 helper — install 与 connect 共用
# =============================================================================

# 把 Motorola 设备的 MDLM (subclass=0a) 接口绑定到 zaurus。
#   - 尚未绑定任何驱动 → 直接 bind zaurus
#   - 已被 cdc_acm 抢占 → 先 unbind 再 bind（修改版 cdc_acm 本不包含 MDLM
#     接口，此分支是原版 cdc_acm 场景下的安全网）
bind_mdlm_to_zaurus() {
    local dev vid pid devname iface sub drv ifacename
    for dev in /sys/bus/usb/devices/*/; do
        vid=$(cat "${dev}idVendor" 2>/dev/null) || true
        pid=$(cat "${dev}idProduct" 2>/dev/null) || true
        [[ "$vid" == "${VENDOR_ID}" && ("$pid" == "${PRODUCT_ID_TOOLS}" || "$pid" == "${PRODUCT_ID_MODEM_TOOLS}") ]] || continue
        devname=$(basename "$dev")
        for iface in "${dev}"${devname}:*; do
            [[ -f "${iface}/bInterfaceNumber" ]] || continue
            # 只绑定 MDLM 接口 (bInterfaceSubClass=0a)
            sub=$(cat "${iface}/bInterfaceSubClass" 2>/dev/null) || true
            [[ "$sub" == "0a" ]] || continue
            drv=$(readlink "${iface}driver" 2>/dev/null | xargs basename 2>/dev/null || true)
            ifacename=$(basename "$iface")
            if [[ "$drv" == "cdc_acm" ]]; then
                info "cdc_acm 抢占了 $ifacename，转接到 zaurus"
                echo "$ifacename" > /sys/bus/usb/drivers/cdc_acm/unbind 2>/dev/null || true
                sleep 0.2
                echo "$ifacename" > /sys/bus/usb/drivers/zaurus/bind 2>/dev/null || true
            elif [[ -z "$drv" || "$drv" == "none" ]]; then
                info "绑定 zaurus 到 $ifacename"
                echo "$ifacename" > /sys/bus/usb/drivers/zaurus/bind 2>/dev/null || true
            fi
        done
    done
}

# =============================================================================
# 临时连接 — 不写任何文件，重启后失效
# =============================================================================
do_connect() {
    set +e

    info "尝试临时连接 MOTOMAGX USBLAN..."

    # --- 步骤1: 检测 USB 设备 ---
    local current_pid
    current_pid=$(lsusb 2>/dev/null | grep -i "${VENDOR_ID}" | grep -oP ":\K[0-9a-f]{4}" | head -1)

    if [[ -z "$current_pid" ]]; then
        error "未检测到 Motorola USB 设备，请确认 USB 已连接"
        exit 1
    fi

    info "检测到 Motorola 设备 (PID: 0x${current_pid})"

    # --- 步骤2: 加载 zaurus 驱动 ---
    modprobe zaurus 2>/dev/null || true
    info "zaurus 驱动已加载"

    # --- 步骤3: 对未绑定的接口手动 bind ---
    bind_mdlm_to_zaurus

    # --- 步骤4: 查找 zaurus 网络接口 ---
    local net_iface=""
    # 由于改为 systemd 异步配置，此处只需进行初步检测并给出提示
    net_iface=$(ip -o link show | awk -F': ' '{print $2}' | grep -E "usb0|enp.*s.*f.*u|enx.*u" | head -1 || true)

    if [[ -z "$net_iface" ]]; then
        warn "USBLAN 网络接口尚未就绪，请等待 systemd 服务自动配置"
    else
        info "网络接口: $net_iface"
        # IP 配置由 systemd 模板服务 (motorola-usblan@.service) 自动处理
    fi

    # --- 步骤6: 等待手机端就绪 ---
    info "等待手机端就绪..."
    sleep 3

    # --- 步骤7: 验证连接 ---
    # 根据设备 PID 确定手机端 IP
    local pid phone_ip_target
    pid=$(cat "/sys/class/net/${net_iface}/device/../idProduct" 2>/dev/null || true)
    case "$pid" in
        6027) phone_ip_target="$EZX_PHONE_IP" ;;
        *)    phone_ip_target="$PHONE_IP" ;;
    esac

    info "测试连接 (手机 IP: ${phone_ip_target})..."
    if ping -c 3 -W 2 "$phone_ip_target" &>/dev/null; then
        ok "连接成功! 手机 IP: ${phone_ip_target}"
        echo ""
        echo "  telnet ${phone_ip_target}"
        echo ""
    else
        warn "ping ${phone_ip_target} 无响应，手机端可能未就绪"
        echo "  接口已配置，可尝试: telnet ${phone_ip_target}"
    fi

    set -e
}

# =============================================================================
# 状态检查
# =============================================================================
do_status() {
    echo "========================================="
    echo "  MOTOMAGX USBLAN 配置状态"
    echo "========================================="
    echo ""

    check_file() {
        if [[ -f "$1" ]]; then
            ok "$1"
        else
            error "$1 (未安装)"
        fi
    }

    check_file "$UDEV_RULES"
    check_file "$SYSTEMD_SERVICE"
    check_file "$NM_CONF"
    check_file "$MODPROBE_CONF"
    check_file "$MODULES_LOAD_CONF"

    # 检查 DKMS 模块
    for mod in "$DKMS_ZAURUS" "$DKMS_CDC_ACM"; do
        if dkms status "$mod" 2>/dev/null | grep -q "installed"; then
            ok "DKMS 模块 $mod (已安装)"
        else
            warn "DKMS 模块 $mod (未安装)"
        fi
    done

    echo ""

    # 检查 zaurus 内核模块
    # /sys/module 判定：内核直接标记，避免 lsmod 管道在加载瞬间的误报
    if [[ -d /sys/module/zaurus ]]; then
        ok "zaurus 模块已加载"
    else
        warn "zaurus 模块未加载"
    fi

    # 检查 zaurus 是否是修改版（支持 6424）
    local zaurus_path
    zaurus_path=$(modinfo -n zaurus 2>/dev/null || true)
    if [[ "$zaurus_path" == *updates* ]] || [[ "$zaurus_path" == *dkms* ]]; then
        ok "zaurus: 修改版 (DKMS, 支持 6424)"
    else
        warn "zaurus: 原版 (不支持 6424)"
    fi

    # 检查 cdc_acm 是否是修改版
    local cdc_acm_path
    cdc_acm_path=$(modinfo -n cdc_acm 2>/dev/null || true)
    if [[ "$cdc_acm_path" == *updates* ]] || [[ "$cdc_acm_path" == *dkms* ]]; then
        ok "cdc_acm: 修改版 (DKMS, 保留 ACM 绑定 + udev 处理 MDLM)"
    else
        warn "cdc_acm: 原版 (未替换)"
    fi

    # 检查 USB 设备
    echo ""
    local usb_info
    usb_info=$(lsusb 2>/dev/null | grep -i "${VENDOR_ID}" || true)
    if [[ -n "$usb_info" ]]; then
        info "USB 设备: $usb_info"
    else
        warn "未检测到 Motorola USB 设备"
    fi

    # 检查网络接口和 IP
    local net_iface
    net_iface=$(ip -o link show | awk -F': ' '{print $2}' | grep -E "usb0|enp.*s.*f.*u|enx.*u" | head -1 || true)
    if [[ -n "$net_iface" ]]; then
        local ip_addr
        ip_addr=$(ip -o addr show dev "$net_iface" 2>/dev/null | grep "inet " | awk '{print $4}' || true)
        if [[ -n "$ip_addr" ]]; then
            ok "网络接口 $net_iface: $ip_addr"
        else
            warn "网络接口 $net_iface: 无 IPv4 地址"
        fi
    else
        warn "无 USBLAN 网络接口"
    fi

    # 检查手机可达性
    echo ""
    if ping -c 1 -W 1 "$PHONE_IP" &>/dev/null; then
        ok "手机 ${PHONE_IP} 可达"
    else
        warn "手机 ${PHONE_IP} 不可达"
    fi
}

# =============================================================================
# 主入口
# =============================================================================
usage() {
    cat <<EOF
Motorola MOTOMAGX USBLAN 一键安装/卸载脚本

适用机型: V8, E6, Z6, E8, ZN5 等全系列 MOTOMAGX 平台设备

用法:
  sudo $0 i          安装持久化配置 (install)
  sudo $0 u          卸载所有配置 (uninstall)
  sudo $0 c          临时连接，不写文件 (connect)
  $0 s               检查状态 (status)

  长命令也支持: install, uninstall, connect, status

DKMS 方案:
  1) 修改版 zaurus: 添加 22b8:6424 的 MDLM 条目，6424 模式自动绑定
  2) 修改版 cdc_acm: 保留 ACM 接口绑定，MDLM 接口由 udev unbind/bind 处理
  不需要 usb_modeswitch，6424 模式下 zaurus 直接绑定 BLAN 接口。
  内核升级后 DKMS 自动重新编译。

EOF
}

case "${1:-}" in
    i|install)
        check_root
        check_deps
        check_secureboot
        echo "========================================="
        echo "  安装 MOTOMAGX USBLAN 持久化配置"
        echo "========================================="
        echo ""
        install_dkms
        install_udev_rules
        install_systemd_service
        install_modprobe_conf
        install_modules_load
        install_nm_conf
        install_link_file
        reload_configs
        echo ""
        ok "持久化配置已安装!"
        echo ""

        if lsusb 2>/dev/null | grep -qi "${VENDOR_ID}"; then
            info "检测到已插入的 Motorola 设备，立即配置连接..."
            # 子 shell 隔离退出码：do_connect 找不到设备会 exit 1，
            # 别让整个 install 流程因此中断
            ( do_connect )
        else
            info "未检测到 Motorola 设备，插入后将自动连接"
            echo "  验证: telnet ${PHONE_IP}"
        fi
        ;;
    u|uninstall)
        check_root
        echo "========================================="
        echo "  卸载 MOTOMAGX USBLAN 配置"
        echo "========================================="
        echo ""
        uninstall_dkms
        uninstall_udev_rules
        uninstall_systemd_service
        uninstall_modprobe_conf
        uninstall_modules_load
        uninstall_nm_conf
        uninstall_link_file
        uninstall_modeswitch_residual
        reload_configs
        echo ""
        ok "卸载完成"
        ;;
    c|connect)
        check_root
        check_deps
        check_secureboot
        # 子 shell 隔离退出码，保持与 install 分支一致
        ( do_connect )
        ;;
    s|status)
        do_status
        ;;
    *)
        usage
        exit 1
        ;;
esac
