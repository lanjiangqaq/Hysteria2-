#!/bin/bash
# Hysteria2 Automated Installation & Management Script
# 特性: 端口跳跃 / 防断流调优 / WARP SOCKS5 智能检测与分流 / 保护无痕卸载

GREEN="\033[32m"
RED="\033[31m"
YELLOW="\033[33m"
CYAN="\033[36m"
RESET="\033[0m"

if [[ $EUID -ne 0 ]]; then
    clear
    echo -e "${RED}错误: 此脚本必须以 root 权限运行!${RESET}" 1>&2
    exit 1
fi

# ================= 基础环境检测与配置获取 =================
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        DETECTED_OS=$NAME
        OS_VERSION=$VERSION_ID
    elif type lsb_release >/dev/null 2>&1; then
        DETECTED_OS=$(lsb_release -si)
        OS_VERSION=$(lsb_release -sr)
    elif [ -f /etc/lsb-release ]; then
        . /etc/lsb-release
        DETECTED_OS=$DISTRIB_ID
        OS_VERSION=$DISTRIB_RELEASE
    elif [ -f /etc/debian_version ]; then
        DETECTED_OS=Debian
        OS_VERSION=$(cat /etc/debian_version)
    elif [ -f /etc/SuSe-release ]; then
        DETECTED_OS=openSUSE
    elif [ -f /etc/redhat-release ]; then
        DETECTED_OS=$(cat /etc/redhat-release | awk '{print $1}')
    else
        DETECTED_OS=$(uname -s)
        OS_VERSION=$(uname -r)
    fi
}

install_packages() {
    detect_os
    echo -e "${YELLOW}检测到操作系统: $DETECTED_OS $OS_VERSION${RESET}"

    if command -v apt-get &> /dev/null; then
        apt-get update -y
        apt-get install -y curl wget openssl gawk ca-certificates socat lsof iptables iproute2 cron lsb-release gnupg
    elif command -v yum &> /dev/null; then
        yum update -y
        yum install -y epel-release
        yum install -y curl wget openssl gawk ca-certificates socat lsof iptables iproute cronie redhat-lsb-core gnupg
    elif command -v dnf &> /dev/null; then
        dnf update -y
        dnf install -y curl wget openssl gawk ca-certificates socat lsof iptables iproute cronie redhat-lsb-core gnupg
    else
        echo -e "${RED}错误: 未找到支持的包管理器，请手动安装依赖。${RESET}"
        exit 1
    fi

    if command -v systemctl &> /dev/null; then
        systemctl enable crond 2>/dev/null || systemctl enable cron 2>/dev/null
        systemctl start crond 2>/dev/null || systemctl start cron 2>/dev/null
    fi
}

get_user_input() {
    echo -e "${CYAN}===== 基础配置信息获取 =====${RESET}"

    while true; do
        read -p "请输入您已解析至本机的真实域名 (必须包含 '.', 用于申请证书与 SNI): " DOMAIN
        if [ -n "$DOMAIN" ]; then
            break
        else
            echo -e "${RED}错误: 域名不能为空，请重新输入。${RESET}"
        fi
    done

    while true; do
        read -p "请输入您的合法邮箱 (用于 Let's Encrypt 通知，例如 admin@example.com): " EMAIL
        if [[ -n "$EMAIL" && "$EMAIL" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
            break
        else
            echo -e "${RED}错误: 邮箱格式不合法，请重新输入。${RESET}"
        fi
    done

    echo -e "${CYAN}===== 伪装站点设置 =====${RESET}"
    read -p "请输入防主动探测的伪装网站 URL (默认: https://www.tesla.com): " MASQUERADE_URL
    if [ -z "$MASQUERADE_URL" ]; then
        MASQUERADE_URL="https://www.tesla.com"
    elif [[ ! "$MASQUERADE_URL" =~ ^https?:// ]]; then
        MASQUERADE_URL="https://${MASQUERADE_URL}"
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
    read -t 15 -p "回车或等待15秒为随机主端口，或者自定义主监听端口请输入(1-65535): " SERVER_PORT
    if [ -z "$SERVER_PORT" ]; then
        if command -v shuf &> /dev/null; then
            SERVER_PORT=$(shuf -i 2000-65000 -n 1)
        else
            SERVER_PORT=$((RANDOM % 63000 + 2000))
        fi
    fi

    if ! [[ "$SERVER_PORT" =~ ^[0-9]+$ ]] || [ "$SERVER_PORT" -lt 1 ] || [ "$SERVER_PORT" -gt 65535 ]; then
        echo -e "${RED}错误: 端口必须是 1-65535 之间的数字${RESET}"
        exit 1
    fi

    echo -e "${CYAN}===== 端口跳跃 (Port Hopping) =====${RESET}"
    read -p "是否启用端口跳跃功能? [y/N]: " ENABLE_PORT_HOP
    if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
        while true; do
            read -p "请输入端口跳跃的范围 (直接回车默认 30000-50000): " PORT_HOP_RANGE
            if [ -z "$PORT_HOP_RANGE" ]; then
                PORT_HOP_RANGE="30000-50000"
            fi
            if [[ "$PORT_HOP_RANGE" =~ ^[0-9]+-[0-9]+$ ]]; then
                PORT_START=$(echo "$PORT_HOP_RANGE" | cut -d'-' -f1)
                PORT_END=$(echo "$PORT_HOP_RANGE" | cut -d'-' -f2)
                if [ "$PORT_START" -ge 1 ] && [ "$PORT_END" -le 65535 ] && [ "$PORT_START" -lt "$PORT_END" ]; then
                    PORT_RANGE_COLON="${PORT_START}:${PORT_END}"
                    break
                else
                    echo -e "${RED}错误: 端口范围无效 (起始需小于结束)${RESET}"
                fi
            else
                echo -e "${RED}错误: 格式不正确，请输入形如 30000-50000 的范围${RESET}"
            fi
        done
    fi
}

# ================= 真实 IP 探测与域名校验 =================
check_domain_and_ip() {
    echo -e "${YELLOW}正在探测本机物理公网 IPv4 并校验 DNS 解析...${RESET}"

    DEFAULT_IFACE=$(ip -4 route ls | awk '/default/ && !/wg|warp|tun|tailscale/ {print $5; exit}')
    if [ -z "$DEFAULT_IFACE" ]; then DEFAULT_IFACE=$(ip -4 route ls | awk '/default/ {print $5; exit}'); fi
    REAL_IPV4=$(curl -s --interface "$DEFAULT_IFACE" -4 https://ipv4.icanhazip.com 2>/dev/null)
    if [ -z "$REAL_IPV4" ]; then REAL_IPV4=$(curl -s -4 https://ipv4.icanhazip.com 2>/dev/null); fi

    DOMAIN_IPV4=$(curl -sH "accept: application/dns-json" "https://cloudflare-dns.com/dns-query?name=$DOMAIN&type=A" | grep -oP '(?<="data":")[^"]*' | grep -E "^([0-9]{1,3}\.){3}[0-9]{1,3}$" | head -n 1)
    DOMAIN_IPV6=$(curl -sH "accept: application/dns-json" "https://cloudflare-dns.com/dns-query?name=$DOMAIN&type=AAAA" | grep -oP '(?<="data":")[^"]*' | grep -E "^[0-9a-fA-F:]+$" | head -n 1)

    if [ -n "$DOMAIN_IPV6" ]; then
        echo -e "${RED}严重警告: 域名存在 AAAA(IPv6) 记录，将导致纯 IPv4 环境下验证超时！请去 DNS 面板删除。${RESET}"
        exit 1
    fi

    if [ -n "$REAL_IPV4" ] && [ "$REAL_IPV4" == "$DOMAIN_IPV4" ]; then
        echo -e "${GREEN}✓ 域名解析强制校验通过。${RESET}"
    else
        echo -e "${RED}✗ 警告: 域名解析的 IP 与本机物理 IP 不匹配！${RESET}"
        read -p "是否强制继续申请证书？(极大概率失败) [y/N]: " FORCE_CONTINUE
        if [[ ! "$FORCE_CONTINUE" =~ ^[Yy]$ ]]; then exit 1; fi
    fi
}

# ================= 防火墙放行 =================
config_firewall_and_nat() {
    echo -e "${YELLOW}正在配置防火墙放行 80 与 UDP 端口...${RESET}"
    systemctl stop nginx apache2 httpd caddy 2>/dev/null || true

    if command -v ufw >/dev/null 2>&1; then
        ufw allow 80/tcp >/dev/null 2>&1
        ufw allow ${SERVER_PORT}/udp >/dev/null 2>&1
        if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
            ufw allow ${PORT_RANGE_COLON}/udp >/dev/null 2>&1
        fi
    fi
    if command -v firewall-cmd >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port=80/tcp >/dev/null 2>&1
        firewall-cmd --permanent --add-port=${SERVER_PORT}/udp >/dev/null 2>&1
        if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
            firewall-cmd --permanent --add-port=${PORT_HOP_RANGE}/udp >/dev/null 2>&1
        fi
        firewall-cmd --reload >/dev/null 2>&1
    fi
    if command -v iptables >/dev/null 2>&1; then
        iptables -I INPUT -p tcp --dport 80 -j ACCEPT >/dev/null 2>&1
        iptables -I INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT >/dev/null 2>&1
        if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
            iptables -I INPUT -p udp --dport ${PORT_RANGE_COLON} -j ACCEPT >/dev/null 2>&1
        fi
    fi

    if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
        cat > /etc/sysctl.d/99-hysteria-nat.conf << EOF
net.netfilter.nf_conntrack_max = 2097152
net.netfilter.nf_conntrack_udp_timeout = 60
net.netfilter.nf_conntrack_udp_timeout_stream = 180
EOF
        modprobe nf_conntrack 2>/dev/null || true
        sysctl -p /etc/sysctl.d/99-hysteria-nat.conf >/dev/null 2>&1
    fi
}

# ================= SOCKS5 分流检测与配置模块 =================
resolve_site_rule() {
    local input="$1"
    local lower=$(echo "$input" | tr '[:upper:]' '[:lower:]' | xargs)
    case "$lower" in
        netflix|openai|chatgpt|google|youtube|twitter|facebook|instagram|tiktok|telegram|spotify|disney|hbo|amazon|apple|microsoft|github|reddit|discord|twitch|steam|linuxdo)
            if [[ "$lower" == "linuxdo" || "$lower" == "linux.do" ]]; then
                echo "suffix:linux.do"
            elif [[ "$lower" == "chatgpt" ]]; then
                echo "geosite:openai"
            else
                echo "geosite:${lower}"
            fi
            ;;
        *)
            if [[ "$lower" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
                echo "suffix:${lower}"
            else
                echo "domain-keyword:${lower}"
            fi
            ;;
    esac
}

download_geo_data() {
    echo -e "${YELLOW}正在从官方拉取最新 geosite/geoip 规则数据库...${RESET}"
    mkdir -p /etc/hysteria
    curl -fsSL -o /etc/hysteria/geosite.dat https://ghfast.top/https://github.com/v2fly/domain-list-community/releases/latest/download/dlc.dat
    curl -fsSL -o /etc/hysteria/geoip.dat https://ghfast.top/https://github.com/v2fly/geoip/releases/latest/download/geoip.dat
    
    if [ -s /etc/hysteria/geosite.dat ] && [ -s /etc/hysteria/geoip.dat ]; then
        echo -e "${GREEN}✓ 规则数据库下载成功${RESET}"
    else
        echo -e "${RED}✗ 规则数据库下载失败，可能导致 geosite/geoip 分流失效！${RESET}"
    fi
}

check_warp_status() {
    WARP_INTERFACE_MSG="${RED}未发现 WARP/wgcf 接口${RESET}"
    WARP_PORT_MSG="${RED}未监听${RESET}"

    # 检测底层网卡接口
    if ip link show | grep -qiE "cloudflarewarp|wgcf|warp"; then
        WARP_INTERFACE_MSG="${GREEN}已存在相关网卡接口 (WARP/wgcf 等)${RESET}"
    elif command -v warp-cli &> /dev/null; then
        WARP_INTERFACE_MSG="${YELLOW}已安装 warp-cli (接口未启动)${RESET}"
    fi

    # 检测本地 40000 端口是否建立监听
    if ss -nlt | grep -q ":40000"; then
        WARP_PORT_MSG="${GREEN}已被监听运行 (127.0.0.1:40000)${RESET}"
    fi
}

setup_warp_socks5() {
    echo -e "${YELLOW}正在探测系统内 WARP 接口与客户端状态...${RESET}"
    
    if command -v warp-cli &> /dev/null; then
        echo -e "${GREEN}✓ 探测到系统已安装官方 warp-cli 客户端。${RESET}"
    elif ip link show | grep -qiE "wgcf|cloudflarewarp"; then
        echo -e "${GREEN}✓ 探测到系统内已存在第三方 WARP/wgcf 网卡接口！${RESET}"
        echo -e "${YELLOW}脚本跳过官方 warp-cli 安装。请确保第三方工具已启用 SOCKS5 并监听端口 40000。${RESET}"
        return 0
    else
        echo -e "${YELLOW}未检测到任何 WARP 接口，准备自动安装官方 warp-cli...${RESET}"
        if command -v apt-get &> /dev/null; then
            curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | gpg --yes --dearmor --output /usr/share/keyrings/cloudflare-warp-archive-keyring.gpg
            echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp-archive-keyring.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" | tee /etc/apt/sources.list.d/cloudflare-client.list > /dev/null
            apt-get update -y
            apt-get install -y cloudflare-warp
        else
            echo -e "${RED}当前系统(非 Debian/Ubuntu)不支持自动安装官方 WARP。请手动部署第三方 SOCKS5 服务。${RESET}"
            return 1
        fi
    fi

    if command -v warp-cli &> /dev/null; then
        echo -e "${YELLOW}正在将 warp-cli 初始化配置为 SOCKS5 代理模式 (端口 40000)...${RESET}"
        warp-cli --accept-tos registration new 2>/dev/null || warp-cli --accept-tos register 2>/dev/null || true
        warp-cli --accept-tos mode proxy 2>/dev/null || warp-cli --accept-tos set-mode proxy 2>/dev/null
        warp-cli --accept-tos proxy port 40000 2>/dev/null || warp-cli --accept-tos set-proxy-port 40000 2>/dev/null
        warp-cli --accept-tos connect 2>/dev/null
        
        sleep 3
        if warp-cli --accept-tos status 2>/dev/null | grep -qi "Connected"; then
            echo -e "${GREEN}✓ WARP SOCKS5 代理已连接成功 (127.0.0.1:40000)${RESET}"
            return 0
        else
            echo -e "${RED}✗ WARP 连接异常，分流规则可能失效。请尝试运行 warp-cli status 检查。${RESET}"
            return 1
        fi
    fi
}

generate_config() {
    local STREAM_RW=$(awk -v min=16777216 -v max=33554432 'BEGIN{srand(); print int(min+rand()*(max-min+1))}')
    local CONN_RW=$(awk -v min=33554432 -v max=83886080 'BEGIN{srand(); print int(min+rand()*(max-min+1))}')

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

quic:
  initStreamReceiveWindow: $STREAM_RW
  maxStreamReceiveWindow: $STREAM_RW
  initConnReceiveWindow: $CONN_RW
  maxConnReceiveWindow: $CONN_RW
EOF

    # 动态写入分流规则 (ACL)
    if [[ "$ENABLE_SPLIT" =~ ^[Yy]$ ]]; then
        cat >> /etc/hysteria/config.yaml << EOF

outbounds:
  - name: warp_socks5
    type: socks5
    socks5:
      addr: 127.0.0.1:40000

acl:
  inline:
EOF
        IFS=',' read -ra SITE_ARR <<< "$SPLIT_SITES_RAW"
        for site in "${SITE_ARR[@]}"; do
            local site_trimmed=$(echo "$site" | xargs)
            if [ -z "$site_trimmed" ]; then continue; fi
            local rule=$(resolve_site_rule "$site_trimmed")
            echo "    - warp_socks5(${rule})" >> /etc/hysteria/config.yaml
        done
        
        cat >> /etc/hysteria/config.yaml << EOF
    - direct(all)
  geosite: /etc/hysteria/geosite.dat
  geoip: /etc/hysteria/geoip.dat
EOF
    fi

    # 持久化存储供管理页面使用
    cat > /etc/hysteria/.install_info << EOF
DOMAIN=$DOMAIN
SERVER_PORT=$SERVER_PORT
HYSTERIA_PASSWORD=$HYSTERIA_PASSWORD
MASQUERADE_URL=$MASQUERADE_URL
ENABLE_PORT_HOP=$ENABLE_PORT_HOP
PORT_HOP_RANGE=$PORT_HOP_RANGE
PORT_RANGE_COLON=$PORT_RANGE_COLON
ENABLE_SPLIT=$ENABLE_SPLIT
SPLIT_SITES_RAW=$SPLIT_SITES_RAW
EOF
}

manage_warp_split() {
    clear
    if [ ! -f /etc/hysteria/.install_info ]; then
        echo -e "${RED}未检测到 Hysteria2 安装信息，请先执行菜单 [1] 完成部署。${RESET}"
        sleep 2
        return
    fi
    
    source /etc/hysteria/.install_info
    check_warp_status
    
    echo -e "${CYAN}===== SOCKS5 (WARP) 分流规则状态中心 =====${RESET}"
    if [[ "$ENABLE_SPLIT" =~ ^[Yy]$ ]]; then
        echo -e "核心分流状态: ${GREEN}已启用${RESET}"
        echo -e "当前拦截目标: ${YELLOW}$SPLIT_SITES_RAW${RESET}"
    else
        echo -e "核心分流状态: ${YELLOW}未启用 (全量直连)${RESET}"
    fi
    echo -e "系统 WARP 网卡: ${WARP_INTERFACE_MSG}"
    echo -e "SOCKS5 出口:    ${WARP_PORT_MSG}"
    echo -e "${CYAN}============================================${RESET}"
    
    read -p "是否需要重置/开启 WARP SOCKS5 分流? (y 开启分流 / n 关闭并恢复直连): " USER_ENABLE_SPLIT
    if [[ "$USER_ENABLE_SPLIT" =~ ^[Yy]$ ]]; then
        if setup_warp_socks5; then
            download_geo_data
            echo -e "\n请输入需要走 WARP 分流的网站，用逗号分隔。"
            echo "支持: netflix, openai, disney, linux.do, example.com 等"
            read -p "分流网站列表: " SPLIT_SITES_RAW
            ENABLE_SPLIT="y"
        else
            ENABLE_SPLIT="n"
            SPLIT_SITES_RAW=""
            echo -e "${YELLOW}设置失败，已自动回退到关闭分流状态。${RESET}"
        fi
    else
        ENABLE_SPLIT="n"
        SPLIT_SITES_RAW=""
        echo -e "${YELLOW}已关闭分流规则，所有流量将默认直连本机网络。${RESET}"
    fi

    generate_config
    systemctl restart hysteria-server
    echo -e "${GREEN}✓ 配置文件重写完成，Hysteria2 服务已重新加载！${RESET}"
    sleep 3
}

# ================= 核心安装主函数 =================
install_hysteria2() {
    get_user_input
    install_packages
    generate_password
    get_port
    
    echo -e "${CYAN}===== SOCKS5 (WARP) 分流初步设置 =====${RESET}"
    read -p "是否立即配置 WARP SOCKS5 流媒体/AI 网站分流? [y/N]: " ENABLE_SPLIT
    if [[ "$ENABLE_SPLIT" =~ ^[Yy]$ ]]; then
        if setup_warp_socks5; then
            download_geo_data
            echo "请输入需分流的网站 (逗号分隔，例如 netflix, openai, linux.do): "
            read -p "分流列表: " SPLIT_SITES_RAW
        else
            ENABLE_SPLIT="n"
        fi
    else
        ENABLE_SPLIT="n"
        SPLIT_SITES_RAW=""
    fi

    check_domain_and_ip

    echo "下载并安装 Hysteria2 官方核心..."
    if ! bash <(curl -fsSL https://get.hy2.sh/); then
        echo -e "${RED}错误: Hysteria2 安装失败${RESET}"; exit 1
    fi

    echo "部署 acme.sh 证书..."
    if [ ! -f "/root/.acme.sh/acme.sh" ]; then curl https://get.acme.sh | sh -s email="$EMAIL"; fi
    /root/.acme.sh/acme.sh --set-default-ca --server letsencrypt
    /root/.acme.sh/acme.sh --register-account -m "$EMAIL" --server letsencrypt >/dev/null 2>&1

    ACME_PRE_HOOK="systemctl stop nginx apache2 httpd caddy 2>/dev/null || true;"
    ACME_POST_HOOK="systemctl start nginx apache2 httpd caddy 2>/dev/null || true;"
    eval "$ACME_PRE_HOOK"
    config_firewall_and_nat

    if ! /root/.acme.sh/acme.sh --issue -d "$DOMAIN" --standalone --listen-v4 -k ec-256 \
        --pre-hook "$ACME_PRE_HOOK" --post-hook "$ACME_POST_HOOK"; then
        echo -e "${RED}证书申请失败！请检查 80 端口与防火墙。${RESET}"; exit 1
    fi

    mkdir -p /etc/hysteria/
    /root/.acme.sh/acme.sh --install-cert -d "$DOMAIN" --ecc \
        --key-file /etc/hysteria/server.key \
        --fullchain-file /etc/hysteria/server.crt \
        --reloadcmd "systemctl restart hysteria-server"

    chown -R hysteria:hysteria /etc/hysteria 2>/dev/null || true
    chmod 600 /etc/hysteria/server.key
    chmod 644 /etc/hysteria/server.crt

    generate_config

    if check_systemd; then
        systemctl daemon-reload
        systemctl enable hysteria-server.service
        systemctl restart hysteria-server.service

        if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then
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
            HOP_STATUS="已启用 (范围: ${PORT_HOP_RANGE} -> ${SERVER_PORT})"
        else
            HOP_STATUS="未启用"
        fi
        sleep 2
    else
        HOP_STATUS="不支持 Systemd，请手动运行"
    fi

    show_client_config
}

show_client_config() {
    local MPORT_PARAM=""
    if [[ "$ENABLE_PORT_HOP" =~ ^[Yy]$ ]]; then MPORT_PARAM="&mport=${PORT_HOP_RANGE}"; fi
    local SPLIT_STATUS="未启用"
    if [[ "$ENABLE_SPLIT" =~ ^[Yy]$ ]]; then SPLIT_STATUS="已启用 (拦截规则: ${SPLIT_SITES_RAW})"; fi

    local connection_link="${HYSTERIA_PASSWORD}@${DOMAIN}:${SERVER_PORT}/?sni=${DOMAIN}${MPORT_PARAM}#${DOMAIN}"

    echo -e "\n${GREEN}===== Hysteria2 安装与配置完成 =====${RESET}"
    echo -e "${CYAN}=========== 配置参数 =============${RESET}"
    echo -e "服务器域名 (SNI): ${YELLOW}${DOMAIN}${RESET}"
    echo -e "主监听端口      : ${YELLOW}${SERVER_PORT}${RESET}"
    echo -e "端口跳跃状态    : ${YELLOW}${HOP_STATUS}${RESET}"
    echo -e "WARP分流状态    : ${YELLOW}${SPLIT_STATUS}${RESET}"
    echo -e "密码            : ${YELLOW}${HYSTERIA_PASSWORD}${RESET}"
    echo -e "服务端伪装站    : ${YELLOW}${MASQUERADE_URL}${RESET}"
    echo -e "${CYAN}==================================${RESET}"
    echo -e "\n${CYAN}连接链接 (URI 格式 - 支持直接复制或导入):${RESET}"
    echo -e "${GREEN}hysteria2://${connection_link}${RESET}\n"
    
    read -n 1 -s -r -p "按任意键返回主菜单..."
}

# ================= 彻底无痕卸载 (保护 WARP 环境) =================
uninstall_hysteria2() {
    echo -e "${YELLOW}开始执行 Hysteria2 彻底无痕卸载程序...${RESET}"

    if command -v systemctl &> /dev/null; then
        systemctl stop hysteria-porthop.service 2>/dev/null || true
        systemctl disable hysteria-porthop.service 2>/dev/null || true
        rm -f /etc/systemd/system/hysteria-porthop.service
    fi

    if command -v iptables &> /dev/null; then
        while iptables -t nat -L PREROUTING -n --line-numbers 2>/dev/null | grep -q "REDIRECT"; do
            RULE_NUM=$(iptables -t nat -L PREROUTING -n --line-numbers 2>/dev/null | grep "REDIRECT" | head -n 1 | awk '{print $1}')
            iptables -t nat -D PREROUTING "$RULE_NUM" 2>/dev/null || break
        done
        source /etc/hysteria/.install_info 2>/dev/null || true
        if [ -n "$SERVER_PORT" ]; then iptables -D INPUT -p udp --dport "$SERVER_PORT" -j ACCEPT 2>/dev/null || true; fi
        if [ -n "$PORT_RANGE_COLON" ]; then iptables -D INPUT -p udp --dport "$PORT_RANGE_COLON" -j ACCEPT 2>/dev/null || true; fi
        iptables -D INPUT -p tcp --dport 80 -j ACCEPT 2>/dev/null || true
    fi

    if command -v systemctl &> /dev/null; then
        systemctl stop hysteria-server.service 2>/dev/null || true
        systemctl disable hysteria-server.service 2>/dev/null || true
        rm -f /etc/systemd/system/hysteria-server.service
        systemctl daemon-reload
        systemctl reset-failed 2>/dev/null || true
    fi

    pkill -9 -f hysteria 2>/dev/null || true

    if command -v curl &> /dev/null; then
        bash <(curl -fsSL https://get.hy2.sh/) --remove 2>/dev/null || true
    fi

    rm -f /etc/sysctl.d/99-hysteria-nat.conf
    rm -rf /etc/hysteria /var/log/hysteria /usr/local/bin/hysteria
    
    if [ -f "/root/.acme.sh/acme.sh" ]; then /root/.acme.sh/acme.sh --uninstall >/dev/null 2>&1 || true; fi
    rm -rf /root/.acme.sh

    if command -v crontab &> /dev/null; then
        for u in root $(cut -f1 -d: /etc/passwd); do
            crontab -u "$u" -l 2>/dev/null | grep -v 'acme.sh' | crontab -u "$u" - 2>/dev/null || true
        done
    fi

    echo -e "${GREEN}======================================================${RESET}"
    echo -e "${GREEN} 卸载完成！Hysteria 2 核心及所有规则痕迹已彻底清除。${RESET}"
    echo -e "${GREEN} 注意：我们没有触碰您的 WARP 接口或配置文件，环境安好无损。${RESET}"
    echo -e "${GREEN}======================================================${RESET}"
    
    rm -f "$(readlink -f "$0")"
    exit 0
}

# ================= 主控制菜单 =================
show_menu() {
    while true; do
        clear
        echo -e "${GREEN}======================================================${RESET}"
        echo -e "${GREEN}      Hysteria 2 自动化部署与管理脚本 (智能分流检测版)      ${RESET}"
        echo -e "${GREEN}======================================================${RESET}"
        echo -e "${CYAN} 1.${RESET} 安装 Hysteria 2 (支持端口跳跃防 QoS 与按需分流)"
        echo -e "${CYAN} 2.${RESET} 彻底无痕卸载 Hysteria 2 (独立清除，绝不破坏 WARP)"
        echo -e "${CYAN} 3.${RESET} 管理 WARP 分流规则 (实时探测 SOCKS5 运行状态与接口)"
        echo -e "${CYAN} 0.${RESET} 退出脚本"
        echo -e "${GREEN}======================================================${RESET}"
        echo ""

        read -p "请输入对应的数字以选择功能: " choice

        case $choice in
            1)
                install_hysteria2
                ;;
            2)
                read -p "确定要彻底无痕卸载 Hysteria 2 吗？[y/N]: " confirm
                if [[ "$confirm" =~ ^[Yy]$ ]]; then uninstall_hysteria2; fi
                ;;
            3)
                manage_warp_split
                ;;
            0)
                echo "已退出脚本。"
                exit 0
                ;;
            *)
                echo -e "${RED}输入错误，请输入有效的数字选项。${RESET}"
                sleep 2
                ;;
        esac
    done
}

show_menu
