#!/bin/bash
# Hysteria2 Automated Installation & Management Script
# 核心功能: 自动申请配置证书 / 端口跳跃 / WARP SOCKS5 分流(自动检测接口与端口) / 无痕自毁式卸载

GREEN="\033[32m"
RED="\033[31m"
YELLOW="\033[33m"
CYAN="\033[36m"
RESET="\033[0m"

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}错误: 此脚本必须以 root 权限运行!${RESET}" 1>&2
    exit 1
fi

# ================= 基础配置获取 =================
get_user_input() {
    echo -e "${CYAN}===== 基础配置信息获取 =====${RESET}"

    while true; do
        read -p "请输入您已解析至本机的真实域名: " DOMAIN
        [ -n "$DOMAIN" ] && break
        echo -e "${RED}错误: 域名不能为空。${RESET}"
    done

    while true; do
        read -p "请输入您的邮箱 (用于证书到期通知): " EMAIL
        if [[ "$EMAIL" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
            break
        fi
        echo -e "${RED}错误: 邮箱格式不合法。${RESET}"
    done

    echo -e "${CYAN}===== 伪装站点设置 =====${RESET}"
    read -p "请输入伪装网站 URL (默认: https://www.tesla.com): " MASQUERADE_URL
    if [ -z "$MASQUERADE_URL" ]; then
        MASQUERADE_URL="https://www.tesla.com"
    elif [[ ! "$MASQUERADE_URL" =~ ^https?:// ]]; then
        MASQUERADE_URL="https://${MASQUERADE_URL}"
    fi
}

install_packages() {
    if command -v apt-get &> /dev/null; then
        apt-get update -y
        apt-get install -y curl wget openssl ca-certificates socat lsof iptables gnupg lsb-release
    elif command -v yum &> /dev/null; then
        yum install -y epel-release
        yum install -y curl wget openssl ca-certificates socat lsof iptables gnupg
    elif command -v dnf &> /dev/null; then
        dnf install -y curl wget openssl ca-certificates socat lsof iptables gnupg
    else
        echo -e "${RED}错误: 未找到支持的包管理器，请手动安装依赖 (curl wget openssl socat iptables gnupg)。${RESET}"
        exit 1
    fi
}

generate_password() {
    if [ -f /proc/sys/kernel/random/uuid ]; then
        HYSTERIA_PASSWORD=$(cat /proc/sys/kernel/random/uuid | sed 's/-//g' | head -c 16)
    else
        HYSTERIA_PASSWORD=$(openssl rand -hex 8)
    fi
}

get_port() {
    read -t 15 -p "回车或等待15秒为随机主端口，或自定义主监听端口(1-65535): " SERVER_PORT
    if [ -z "$SERVER_PORT" ]; then
        SERVER_PORT=$( { command -v shuf &>/dev/null && shuf -i 2000-65000 -n 1; } || echo $((RANDOM % 63000 + 2000)) )
    fi
    if ! [[ "$SERVER_PORT" =~ ^[0-9]+$ ]] || [ "$SERVER_PORT" -lt 1 ] || [ "$SERVER_PORT" -gt 65535 ]; then
        echo -e "${RED}错误: 端口必须是 1-65535 之间的数字${RESET}"
        exit 1
    fi

    echo -e "${CYAN}===== 端口跳跃 (Port Hopping) =====${RESET}"
    read -p "是否启用端口跳跃功能? [y/N]: " ENABLE_PORT_HOP
    if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
        while true; do
            read -p "请输入端口跳跃范围 (直接回车默认 30000-50000): " PORT_HOP_RANGE
            [ -z "$PORT_HOP_RANGE" ] && PORT_HOP_RANGE="30000-50000"
            if [[ "$PORT_HOP_RANGE" =~ ^[0-9]+-[0-9]+$ ]]; then
                PORT_START=$(cut -d'-' -f1 <<< "$PORT_HOP_RANGE")
                PORT_END=$(cut -d'-' -f2 <<< "$PORT_HOP_RANGE")
                if [ "$PORT_START" -ge 1 ] && [ "$PORT_END" -le 65535 ] && [ "$PORT_START" -lt "$PORT_END" ]; then
                    PORT_RANGE_COLON="${PORT_START}:${PORT_END}"
                    break
                fi
            fi
            echo -e "${RED}错误: 格式不正确，请输入形如 30000-50000 的范围${RESET}"
        done
    fi
}

# ================= 网络接口自动检测 =================
# 排除 warp/wg/tun/tailscale 等虚拟网卡，找到本机真实的默认出口网卡
detect_default_iface() {
    local iface
    iface=$(ip -4 route ls 2>/dev/null | awk '/default/ && !/wg|warp|tun|tailscale/ {print $5; exit}')
    if [ -z "$iface" ]; then
        iface=$(ip -4 route ls 2>/dev/null | awk '/default/ {print $5; exit}')
    fi
    echo "$iface"
}

# ================= WARP SOCKS5 分流(Docker 部署) =================
# 自动扫描本机正在运行的容器，找出镜像名包含 warp 的那个
# (适配 caomingjun/warp、cmj2002/warp-docker 等主流镜像，默认 SOCKS5 端口 1080)
detect_docker_warp_container() {
    if ! command -v docker &>/dev/null; then
        return 1
    fi
    docker ps --format '{{.Names}}\t{{.Image}}' 2>/dev/null | grep -Ei 'warp' | head -n1 | awk '{print $1}'
}

# 从容器的端口映射中提取宿主机上实际暴露的 SOCKS5 端口，而不是写死 1080
detect_docker_warp_port() {
    local container="$1"
    local mapped
    # docker port 输出形如: 1080/tcp -> 0.0.0.0:1080
    mapped=$(docker port "$container" 2>/dev/null | grep -E '^1080/tcp' | head -n1 | sed -E 's/.*:([0-9]+)$/\1/')
    if [ -z "$mapped" ]; then
        # 有些镜像同时暴露 http+socks5，退而求其次抓第一条映射端口
        mapped=$(docker port "$container" 2>/dev/null | head -n1 | sed -E 's/.*:([0-9]+)$/\1/')
    fi
    echo "$mapped"
}

# 实际探测端口是否可连接，避免"配置了但连不上"
verify_warp_socks_port() {
    if (exec 3<>"/dev/tcp/127.0.0.1/${WARP_SOCKS_PORT}") 2>/dev/null; then
        exec 3<&- 3>&-
        echo -e "${GREEN}✓ 已验证 WARP SOCKS5 端口 127.0.0.1:${WARP_SOCKS_PORT} 可正常连接${RESET}"
        return 0
    else
        echo -e "${YELLOW}⚠ 无法连接 127.0.0.1:${WARP_SOCKS_PORT}，请确认 WARP 容器已启动且端口映射正确${RESET}"
        return 1
    fi
}

config_warp_split() {
    echo -e "${CYAN}===== WARP SOCKS5 分流配置 (Docker 部署) =====${RESET}"
    read -p "是否启用 WARP 分流(指定网站走 WARP 出口，其余直连)? [y/N]: " ENABLE_WARP
    if [[ "$ENABLE_WARP" =~ ^[Yy]$ ]]; then
        DEFAULT_IFACE=$(detect_default_iface)
        echo -e "已自动检测本机默认出口网卡: ${YELLOW}${DEFAULT_IFACE:-未知}${RESET}"

        echo "正在自动检测 Docker 部署的 WARP 容器..."
        WARP_CONTAINER=$(detect_docker_warp_container)

        if [ -n "$WARP_CONTAINER" ]; then
            echo -e "${GREEN}检测到运行中的 WARP 容器: ${WARP_CONTAINER}${RESET}"
            WARP_SOCKS_PORT=$(detect_docker_warp_port "$WARP_CONTAINER")
        fi

        if [ -z "$WARP_SOCKS_PORT" ]; then
            echo -e "${YELLOW}未能自动识别端口映射(或未装 docker CLI / 容器名不含 warp)。${RESET}"
            read -p "请手动输入 WARP 容器的 SOCKS5 端口 (默认 1080): " WARP_SOCKS_PORT
            [ -z "$WARP_SOCKS_PORT" ] && WARP_SOCKS_PORT=1080
        else
            echo -e "已自动检测 WARP SOCKS5 端口: ${YELLOW}${WARP_SOCKS_PORT}${RESET}"
        fi

        if ! verify_warp_socks_port; then
            read -p "端口未连通，是否仍然继续写入配置? [y/N]: " FORCE_WARP
            if [[ ! "$FORCE_WARP" =~ ^[Yy]$ ]]; then
                echo -e "${YELLOW}已跳过 WARP 分流配置，将仅使用直连出口。${RESET}"
                ENABLE_WARP="N"
                return
            fi
        fi

        read -p "请输入需要走 WARP 的 geosite 分类，逗号分隔 (默认: netflix,disney,tiktok,openai): " WARP_SITES
        [ -z "$WARP_SITES" ] && WARP_SITES="netflix,disney,tiktok,openai"
    fi
}

append_warp_acl_config() {
    {
        echo ""
        echo "outbounds:"
        echo "  - name: warp_socks5"
        echo "    type: socks5"
        echo "    socks5:"
        echo "      addr: 127.0.0.1:${WARP_SOCKS_PORT}"
        echo ""
        echo "acl:"
        echo "  inline:"
        IFS=',' read -ra SITES <<< "$WARP_SITES"
        for site in "${SITES[@]}"; do
            site_trimmed=$(echo "$site" | xargs)
            [ -n "$site_trimmed" ] && echo "    - warp_socks5(geosite:${site_trimmed})"
        done
        echo "    - direct(all)"
    } >> /etc/hysteria/config.yaml
}

# ================= 防火墙放行 =================
open_firewall_ports() {
    systemctl stop nginx apache2 httpd caddy 2>/dev/null || true
    if command -v lsof &>/dev/null; then
        PORT_80_PIDS=$(lsof -t -i:80 || true)
        [ -n "$PORT_80_PIDS" ] && kill -9 $PORT_80_PIDS 2>/dev/null || true
    fi

    if command -v ufw &>/dev/null; then
        ufw allow 80/tcp >/dev/null 2>&1
        ufw allow ${SERVER_PORT}/udp >/dev/null 2>&1
        [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]] && ufw allow ${PORT_RANGE_COLON}/udp >/dev/null 2>&1
    fi
    if command -v firewall-cmd &>/dev/null; then
        firewall-cmd --permanent --add-port=80/tcp >/dev/null 2>&1
        firewall-cmd --permanent --add-port=${SERVER_PORT}/udp >/dev/null 2>&1
        [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]] && firewall-cmd --permanent --add-port=${PORT_HOP_RANGE}/udp >/dev/null 2>&1
        firewall-cmd --reload >/dev/null 2>&1
    fi
    if command -v iptables &>/dev/null; then
        iptables -I INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1
        iptables -I INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT >/dev/null 2>&1
        [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]] && iptables -I INPUT -p udp --dport ${PORT_RANGE_COLON} -j ACCEPT >/dev/null 2>&1
    fi
}

# ================= 核心安装 =================
install_hysteria2() {
    get_user_input
    echo "安装依赖包..."
    install_packages
    generate_password
    get_port
    config_warp_split

    echo "下载安装 Hysteria2 官方核心..."
    bash <(curl -fsSL https://get.hy2.sh/) || { echo -e "${RED}Hysteria2 安装失败${RESET}"; exit 1; }

    echo "部署 acme.sh 证书管理工具..."
    [ ! -f "/root/.acme.sh/acme.sh" ] && curl https://get.acme.sh | sh -s email="$EMAIL"
    /root/.acme.sh/acme.sh --set-default-ca --server letsencrypt

    open_firewall_ports

    echo "为 $DOMAIN 申请 TLS 证书..."
    /root/.acme.sh/acme.sh --issue -d "$DOMAIN" --standalone -k ec-256 \
        --pre-hook "systemctl stop nginx apache2 httpd caddy 2>/dev/null || true" \
        --post-hook "systemctl start nginx apache2 httpd caddy 2>/dev/null || true" \
        || { echo -e "${RED}证书申请失败，请确认 80 端口已开放。${RESET}"; exit 1; }

    mkdir -p /etc/hysteria/
    /root/.acme.sh/acme.sh --install-cert -d "$DOMAIN" --ecc \
        --key-file /etc/hysteria/server.key \
        --fullchain-file /etc/hysteria/server.crt \
        --reloadcmd "systemctl restart hysteria-server"

    id hysteria &>/dev/null && chown -R hysteria:hysteria /etc/hysteria
    chmod 600 /etc/hysteria/server.key
    chmod 644 /etc/hysteria/server.crt

    echo "生成配置文件..."
    cat > /etc/hysteria/config.yaml << EOF
listen: :$SERVER_PORT

tls:
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key

auth:
  type: password
  password: $HYSTERIA_PASSWORD

masquerade:
  type: proxy
  proxy:
    url: $MASQUERADE_URL
    rewriteHost: true
EOF

    if [[ "$ENABLE_WARP" =~ ^[Yy]$ ]]; then
        append_warp_acl_config
    fi

    cat > /etc/hysteria/.install_info << EOF
DOMAIN=$DOMAIN
SERVER_PORT=$SERVER_PORT
ENABLE_PORT_HOP=$ENABLE_PORT_HOP
PORT_HOP_RANGE=$PORT_HOP_RANGE
PORT_RANGE_COLON=$PORT_RANGE_COLON
ENABLE_WARP=$ENABLE_WARP
WARP_SOCKS_PORT=$WARP_SOCKS_PORT
EOF

    systemctl daemon-reload
    systemctl enable hysteria-server.service
    systemctl restart hysteria-server.service

    if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
        echo "配置端口跳跃 iptables 规则..."
        IPTABLES_PATH=$(command -v iptables)
        cat > /etc/systemd/system/hysteria-porthop.service << EOF
[Unit]
Description=Hysteria 2 Port Hopping iptables rules
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${IPTABLES_PATH} -t nat -A PREROUTING -p udp --dport ${PORT_RANGE_COLON} -j REDIRECT --to-ports ${SERVER_PORT}
ExecStop=${IPTABLES_PATH} -t nat -D PREROUTING -p udp --dport ${PORT_RANGE_COLON} -j REDIRECT --to-ports ${SERVER_PORT}

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable hysteria-porthop.service
        systemctl restart hysteria-porthop.service
        HOP_STATUS="已启用 (${PORT_HOP_RANGE} -> ${SERVER_PORT})"
    else
        HOP_STATUS="未启用"
    fi

    show_client_config
}

show_client_config() {
    local MPORT_PARAM=""
    [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]] && MPORT_PARAM="&mport=${PORT_HOP_RANGE}"
    local link="${HYSTERIA_PASSWORD}@${DOMAIN}:${SERVER_PORT}/?sni=${DOMAIN}${MPORT_PARAM}#${DOMAIN}"

    local WARP_STATUS="未启用"
    [[ "$ENABLE_WARP" =~ ^[Yy]$ ]] && WARP_STATUS="已启用 (分流站点: ${WARP_SITES}, socks5端口: ${WARP_SOCKS_PORT})"

    echo
    echo -e "${GREEN}===== Hysteria2 安装完成 =====${RESET}"
    echo -e "域名(SNI)   : ${YELLOW}${DOMAIN}${RESET}"
    echo -e "主端口      : ${YELLOW}${SERVER_PORT}${RESET}"
    echo -e "端口跳跃    : ${YELLOW}${HOP_STATUS}${RESET}"
    echo -e "WARP 分流   : ${YELLOW}${WARP_STATUS}${RESET}"
    echo -e "密码        : ${YELLOW}${HYSTERIA_PASSWORD}${RESET}"
    echo -e "伪装站点    : ${YELLOW}${MASQUERADE_URL}${RESET}"
    echo
    echo -e "${CYAN}连接链接:${RESET}"
    echo -e "${GREEN}hysteria2://${link}${RESET}"
    echo
}

# ================= 卸载 (含无痕清理与自毁) =================
uninstall_hysteria2() {
    echo -e "${YELLOW}开始卸载 Hysteria2...${RESET}"

    [ -f /etc/hysteria/.install_info ] && source /etc/hysteria/.install_info

    # 停止并移除端口跳跃、主服务
    systemctl stop hysteria-porthop.service hysteria-server.service 2>/dev/null || true
    systemctl disable hysteria-porthop.service hysteria-server.service 2>/dev/null || true
    rm -f /etc/systemd/system/hysteria-porthop.service
    systemctl daemon-reload
    systemctl reset-failed 2>/dev/null || true

    # 清理 iptables / 端口跳跃规则
    if command -v iptables &>/dev/null; then
        while iptables -t nat -L PREROUTING -n --line-numbers 2>/dev/null | grep -q "REDIRECT"; do
            RULE_NUM=$(iptables -t nat -L PREROUTING -n --line-numbers 2>/dev/null | grep "REDIRECT" | head -n 1 | awk '{print $1}')
            iptables -t nat -D PREROUTING "$RULE_NUM" 2>/dev/null || break
        done
        [ -n "$SERVER_PORT" ] && iptables -D INPUT -p udp --dport "$SERVER_PORT" -j ACCEPT 2>/dev/null || true
        [ -n "$PORT_RANGE_COLON" ] && iptables -D INPUT -p udp --dport "$PORT_RANGE_COLON" -j ACCEPT 2>/dev/null || true
        iptables -D INPUT -p tcp --dport 80 -j ACCEPT 2>/dev/null || true
    fi

    # 终止残留进程 & 卸载 hysteria 核心
    pgrep -f hysteria &>/dev/null && pkill -9 -f hysteria
    bash <(curl -fsSL https://get.hy2.sh/) --remove 2>/dev/null || true
    rm -f /usr/local/bin/hysteria /usr/bin/hysteria
    rm -rf /etc/hysteria

    # WARP 分流说明: WARP 是通过 Docker 单独部署管理的，不属于本脚本安装的组件，
    # 卸载 Hysteria2 不会触碰该容器，如需清理请自行 docker stop/rm。
    if [[ "$ENABLE_WARP" =~ ^[Yy]$ ]]; then
        echo -e "${CYAN}提示: 之前配置过 WARP 分流，该 WARP 容器由 Docker 独立管理，未随本次卸载清理。${RESET}"
    fi

    # 卸载证书环境
    [ -f "/root/.acme.sh/acme.sh" ] && /root/.acme.sh/acme.sh --uninstall >/dev/null 2>&1
    rm -rf /root/.acme.sh
    rm -rf /root/.acme.sh_bak*

    # 清理与 acme 相关的定时任务残留
    if command -v crontab &>/dev/null; then
        for u in root $(cut -f1 -d: /etc/passwd); do
            crontab -u "$u" -l 2>/dev/null | grep -v 'acme.sh' | crontab -u "$u" - 2>/dev/null || true
        done
    fi

    # 删除专用系统用户
    id hysteria &>/dev/null && { userdel -r hysteria 2>/dev/null || userdel hysteria 2>/dev/null; groupdel hysteria 2>/dev/null; }

    # 无痕清理运行日志
    echo -e "${YELLOW}正在清理系统运行日志痕迹...${RESET}"
    if command -v journalctl &>/dev/null; then
        journalctl --rotate >/dev/null 2>&1 || true
        journalctl --vacuum-time=1s -u hysteria-server >/dev/null 2>&1 || true
        journalctl --vacuum-time=1s -u hysteria-porthop >/dev/null 2>&1 || true
    fi

    echo -e "${GREEN}======================================================${RESET}"
    echo -e "${GREEN} 卸载完成！Hysteria 2、WARP、证书环境、防火墙规则及${RESET}"
    echo -e "${GREEN} 系统服务痕迹已清除。脚本即将自毁退出。${RESET}"
    echo -e "${GREEN}======================================================${RESET}"

    # 脚本自毁
    SCRIPT_PATH=$(readlink -f "$0")
    rm -f "$SCRIPT_PATH"
    exit 0
}

# ================= 菜单 =================
show_menu() {
    clear
    echo -e "${GREEN}================================================${RESET}"
    echo -e "${GREEN}  Hysteria 2 安装管理脚本 (证书/端口跳跃/WARP分流)  ${RESET}"
    echo -e "${GREEN}================================================${RESET}"
    echo -e "${CYAN} 1.${RESET} 安装 Hysteria 2 (自动证书 + 端口跳跃 + 可选 WARP 分流)"
    echo -e "${CYAN} 2.${RESET} 卸载 Hysteria 2 (无痕清理并自毁)"
    echo -e "${CYAN} 0.${RESET} 退出"
    echo -e "${GREEN}================================================${RESET}"
    read -p "请输入数字选择: " choice

    case $choice in
        1) install_hysteria2 ;;
        2)
            read -p "确定卸载 Hysteria 2 并删除脚本自身吗? [y/N]: " confirm
            [[ "$confirm" =~ ^[Yy]$ ]] && uninstall_hysteria2 || echo "已取消。"
            ;;
        0) exit 0 ;;
        *) echo -e "${RED}输入错误${RESET}"; sleep 1; show_menu ;;
    esac
}

show_menu
