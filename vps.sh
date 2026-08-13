#!/usr/bin/env bash
#
# vps.sh — 在任何 Linux 容器内一键开启 SSH, 让容器变成一台可远程登录的 VPS
#
# 一键安装 (在目标容器内执行):
#   curl -fsSL https://raw.githubusercontent.com/<USER>/<REPO>/main/vps.sh | bash
#
# 常用参数:
#   curl -fsSL <URL>/vps.sh | bash -s -- --password mypass          # 同时设置密码
#   curl -fsSL <URL>/vps.sh | bash -s -- --tunnel bore              # 指定隧道方式
#   curl -fsSL <URL>/vps.sh | bash -s -- --direct                   # 容器有公网端口时直连
#   curl -fsSL <URL>/vps.sh | bash -s -- --restore                  # 重启后恢复 sshd + 隧道
#
# 支持: Debian/Ubuntu/Alpine/CentOS/Fedora/Arch 等主流发行版
# 支持 root 与非 root 用户; 自动判断 systemd / sysvinit / 裸机直接运行

set -euo pipefail

# ================= 参数 =================
SSH_PORT="${SSHD_PORT:-22}"
TUNNEL_MODE="${TUNNEL:-auto}"        # auto | direct | bore | localrun | cloudflare | none
SSH_PASSWORD="${PASSWORD:-}"
PUBLIC_IP_HINT="${PUBLIC_IP:-}"
HOSTKEY_USER="${SSH_USER:-}"
RESTORE_MODE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --password)      SSH_PASSWORD="$2"; shift 2 ;;
    --port)          SSH_PORT="$2"; shift 2 ;;
    --tunnel)        TUNNEL_MODE="$2"; shift 2 ;;
    --direct)        TUNNEL_MODE="direct"; shift ;;
    --public-ip)     PUBLIC_IP_HINT="$2"; shift 2 ;;
    --user)          HOSTKEY_USER="$2"; shift 2 ;;
    --restore)       RESTORE_MODE=1; shift ;;
    *) shift ;;
  esac
done

color() { echo -e "\033[1;32m[+] $*\033[0m"; }
info()  { echo -e "\033[1;36m[*] $*\033[0m"; }
warn()  { echo -e "\033[1;33m[!] $*\033[0m" >&2; }
die()   { echo -e "\033[1;31m[x] $*\033[0m" >&2; exit 1; }

STATUS_FILE="$HOME/.vps-status.json"

# ================= 环境探测 =================
IS_ROOT=0; [[ "$(id -u)" == "0" ]] && IS_ROOT=1
SSH_USER="$(id -un)"
[[ -n "$HOSTKEY_USER" ]] && SSH_USER="$HOSTKEY_USER"

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) BORE_ARCH="x86_64" ;;
  aarch64|arm64) BORE_ARCH="aarch64" ;;
  *) BORE_ARCH="$ARCH" ;;
esac
OS="$(uname -s | tr 'A-Z' 'a-z')"
[[ "$OS" == "darwin" ]] && OS="macos"
[[ "$OS" == "linux" ]] && OS="linux"
[[ "$OS" == *"mingw"* || "$OS" == *"cygwin"* ]] && die "不支持 Windows, 请在 Linux 容器内运行"

info "环境: 用户=$SSH_USER root=$IS_ROOT arch=$ARCH os=$OS"

# ================= 安装 openssh-server =================
install_sshd() {
  if command -v sshd >/dev/null 2>&1; then
    color "openssh-server 已存在"
    return 0
  fi
  color "安装 openssh-server..."
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq openssh-server curl >/dev/null 2>&1 || apt-get install -y -qq openssh-server >/dev/null
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache openssh curl >/dev/null 2>&1 || apk add --no-cache openssh >/dev/null
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q openssh-server openssh-clients curl >/dev/null 2>&1
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q openssh-server curl >/dev/null 2>&1
  elif command -v microdnf >/dev/null 2>&1; then
    microdnf install -y openssh-server curl >/dev/null 2>&1
  elif command -v pacman >/dev/null 2>&1; then
    pacman -Sy --noconfirm openssh >/dev/null 2>&1
  elif command -v zypper >/dev/null 2>&1; then
    zypper --non-interactive install openssh >/dev/null 2>&1
  fi
  command -v sshd >/dev/null 2>&1 || die "openssh-server 安装失败, 请手动安装"
}

# ================= 密钥准备 =================
setup_keys() {
  color "生成 SSH 密钥..."
  local HOME_DIR="$HOME"
  if [[ "$IS_ROOT" == "1" && -n "$SSH_USER" && "$SSH_USER" != "root" ]] && id "$SSH_USER" >/dev/null 2>&1; then
    HOME_DIR="$(eval echo ~$SSH_USER)"
  fi
  mkdir -p "$HOME_DIR/.ssh" && chmod 700 "$HOME_DIR/.ssh"

  # 主机密钥 (必须, 否则 sshd 拒绝启动)
  if [[ ! -f /etc/ssh/ssh_host_ed25519_key ]] && ! ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1; then
    ssh-keygen -A >/dev/null 2>&1 || true
  fi
  # 非 root 无法写 /etc/ssh, 把主机密钥放用户目录
  if [[ "$IS_ROOT" != "1" ]]; then
    if ! ls /etc/ssh/ssh_host_*_key >/dev/null 2>&1 && ! ls "$HOME_DIR/.ssh/host_key"* >/dev/null 2>&1; then
      ssh-keygen -t ed25519 -N "" -f "$HOME_DIR/.ssh/host_key" >/dev/null 2>&1 || true
    fi
  fi

  # 客户端密钥 (供用户远程下载使用)
  CLIENT_KEY="$HOME_DIR/.ssh/vps_key"
  if [[ ! -f "$CLIENT_KEY" ]]; then
    ssh-keygen -t ed25519 -N "" -f "$CLIENT_KEY" -C "vps-$SSH_USER" >/dev/null 2>&1 || true
  fi
  [[ -f "$CLIENT_KEY.pub" ]] || ssh-keygen -y -f "$CLIENT_KEY" > "$CLIENT_KEY.pub" 2>/dev/null || true

  # authorized_keys
  AUTH="$HOME_DIR/.ssh/authorized_keys"
  touch "$AUTH" && chmod 600 "$AUTH"
  grep -qF "$(cat "$CLIENT_KEY.pub" 2>/dev/null)" "$AUTH" 2>/dev/null || cat "$CLIENT_KEY.pub" >> "$AUTH" 2>/dev/null || true
  # 允许用户自行追加自己的公钥
  if [[ -f "$HOME_DIR/.ssh/extra_keys" ]]; then
    while read -r k; do
      grep -qF "$k" "$AUTH" 2>/dev/null || echo "$k" >> "$AUTH" 2>/dev/null || true
    done < "$HOME_DIR/.ssh/extra_keys"
  fi
  [[ "$IS_ROOT" == "1" ]] && chown -R root:root "$HOME_DIR/.ssh"
}

# ================= sshd 配置 =================
configure_sshd() {
  color "配置 sshd (端口 $SSH_PORT)..."
  local SSHD_CONFIG="/etc/ssh/sshd_config"
  if [[ "$IS_ROOT" != "1" ]]; then
    SSHD_CONFIG="$HOME/.ssh/sshd_config"
    cat > "$SSHD_CONFIG" <<EOF
Port $SSH_PORT
HostKey $HOME/.ssh/host_key
AuthorizedKeysFile $HOME/.ssh/authorized_keys
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication ${SSH_PASSWORD:+yes}
EOF
  else
    [[ -f "$SSHD_CONFIG" ]] || touch "$SSHD_CONFIG"
    for line in "Port $SSH_PORT" "PermitRootLogin yes" "PubkeyAuthentication yes" "PasswordAuthentication ${SSH_PASSWORD:+yes}" "UsePAM ${SSH_PASSWORD:+yes}" "PermitEmptyPasswords no"; do
      grep -q "^${line%% *}" "$SSHD_CONFIG" 2>/dev/null || echo "$line" >> "$SSHD_CONFIG"
    done
  fi
  # root 密码
  if [[ "$IS_ROOT" == "1" && -n "$SSH_PASSWORD" ]]; then
    echo "root:$SSH_PASSWORD" | chpasswd >/dev/null 2>&1 || true
  fi
  # 非 root 用户密码
  if [[ -n "$SSH_PASSWORD" && "$IS_ROOT" == "0" ]]; then
    echo "$SSH_USER:$SSH_PASSWORD" | chpasswd >/dev/null 2>&1 || true
  fi
}

# ================= 启动 sshd =================
start_sshd() {
  color "启动 sshd..."
  if command -v systemctl >/dev/null 2>&1 && systemctl is-system-running >/dev/null 2>&1; then
    systemctl restart sshd 2>/dev/null || systemctl restart ssh 2>/dev/null || true
  elif command -v service >/dev/null 2>&1; then
    service ssh restart >/dev/null 2>&1 || service sshd restart >/dev/null 2>&1 || true
  fi
  # 兜底: 直接运行 (先杀掉旧实例)
  pkill -f "/usr/sbin/sshd" >/dev/null 2>&1 || true
  sleep 1
  if [[ "$IS_ROOT" == "1" ]]; then
    /usr/sbin/sshd >/dev/null 2>&1 || true
  else
    /usr/sbin/sshd -f "$HOME/.ssh/sshd_config" >/dev/null 2>&1 || \
      sshd -f "$HOME/.ssh/sshd_config" >/dev/null 2>&1 || true
  fi
  sleep 1
  ss -tlnp 2>/dev/null | grep -q ":$SSH_PORT " || pgrep -f sshd >/dev/null || \
    warn "sshd 启动状态未确认, 请检查 (ps aux | grep sshd)"
}

# ================= 持久化 (重启后自动恢复) =================
persist() {
  color "写入开机自启..."
  local CMD_LINE="nohup bash $0 --restore >/dev/null 2>&1 &"
  if [[ "$IS_ROOT" == "1" ]]; then
    local RC="/etc/rc.local"
    if [[ ! -f "$RC" ]]; then
      printf '#!/bin/sh\n%s\n' "$CMD_LINE" > "$RC" && chmod +x "$RC"
    else
      grep -qF "$0 --restore" "$RC" || sed -i "s|^exit 0|$CMD_LINE\nexit 0|" "$RC"
    fi
    if command -v cron >/dev/null 2>&1; then
      (crontab -l 2>/dev/null | grep -vF "$0 --restore"; echo "@reboot $CMD_LINE") | crontab -
    fi
  else
    (crontab -l 2>/dev/null | grep -vF "$0 --restore"; echo "@reboot $CMD_LINE") | crontab - 2>/dev/null || true
    [[ -f "$HOME/.bashrc" ]] && grep -qF "$0 --restore" "$HOME/.bashrc" || \
      echo "$CMD_LINE" >> "$HOME/.bashrc" 2>/dev/null || true
  fi
}

# ================= 公网探测 =================
detect_public_ip() {
  [[ -n "$PUBLIC_IP_HINT" ]] && { echo "$PUBLIC_IP_HINT"; return; }
  for url in https://api.ipify.org https://ipinfo.io/ip https://ifconfig.me; do
    local ip
    ip="$(curl -fsSL --max-time 8 "$url" 2>/dev/null | head -c 64 | grep -oE '^[0-9.]+$')" && [[ -n "$ip" ]] && { echo "$ip"; return; }
  done
  echo ""
}

# ================= 隧道 =================
start_bore() {
  color "启动 bore.pub 隧道..."
  local BORE_BIN="$HOME/.vps/bore"
  mkdir -p "$HOME/.vps"
  if [[ ! -x "$BORE_BIN" ]]; then
    local URL="https://github.com/ekzhang/bore/releases/latest/download/bore-${BORE_ARCH}-${OS}"
    curl -fsSL --max-time 60 "$URL" -o "$BORE_BIN" || die "bore 下载失败: $URL"
    chmod +x "$BORE_BIN"
  fi
  nohup "$BORE_BIN" local "$SSH_PORT" --to bore.pub > "$HOME/.vps/bore.log" 2>&1 &
  sleep 4
  grep -oE "port [0-9]+" "$HOME/.vps/bore.log" 2>/dev/null | head -1 | grep -oE "[0-9]+" || true
}

start_localrun() {
  color "启动 localhost.run 隧道..."
  mkdir -p "$HOME/.vps"
  nohup ssh -o StrictHostKeyChecking=no -o ServerAliveInterval=60 -N \
    -R 0:localhost:"$SSH_PORT" nokey@localhost.run > "$HOME/.vps/localrun.log" 2>&1 &
  sleep 8
  grep -oE "tcp://[a-z0-9.-]+:[0-9]+|ssh -p [0-9]+ [a-z0-9]+@[a-z0-9.-]+" "$HOME/.vps/localrun.log" 2>/dev/null | head -1 || true
}

start_cloudflare() {
  color "启动 Cloudflare 隧道 (tcp)..."
  local BIN="$HOME/.vps/cloudflared"
  mkdir -p "$HOME/.vps"
  if [[ ! -x "$BIN" ]]; then
    curl -fsSL --max-time 60 "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-${OS}-${BORE_ARCH}" -o "$BIN" \
      || die "cloudflared 下载失败"
    chmod +x "$BIN"
  fi
  nohup "$BIN" tunnel --no-autoupdate --url "ssh://localhost:${SSH_PORT}" > "$HOME/.vps/cf.log" 2>&1 &
  sleep 8
  grep -oE "https://[a-z0-9-]+\.trycloudflare\.com" "$HOME/.vps/cf.log" 2>/dev/null | head -1 || true
}

# ================= 输出 =================
print_conn() {
  local host="$1" port="$2" extra="$3"
  local HOME_DIR="$HOME"
  [[ "$IS_ROOT" == "1" && -n "$SSH_USER" && "$SSH_USER" != "root" ]] && HOME_DIR="$(eval echo ~$SSH_USER)"
  cat <<EOF

============================================================
  VPS 就绪!
============================================================
  用户名    : $SSH_USER
  密钥认证  : $HOME_DIR/.ssh/vps_key (私钥, 请下载)
  主机密钥  : 已自动生成
$( [[ -n "$SSH_PASSWORD" ]] && echo "  密码认证  : $SSH_PASSWORD (root)")

  直接连接:
    ssh -i $HOME_DIR/.ssh/vps_key -p $port $SSH_USER@$host

  追加到本地 ~/.ssh/config:
    Host vps-$SSH_USER
      HostName $host
      Port $port
      User $SSH_USER
      IdentityFile ~/.ssh/vps_key
      StrictHostKeyChecking no

  之后只需: ssh vps-$SSH_USER
$( [[ -n "$extra" ]] && echo "  备注      : $extra" )
============================================================
EOF
}

# ================= 主流程 =================
install_sshd
setup_keys
configure_sshd

if [[ "$RESTORE_MODE" == "1" ]]; then
  info "恢复模式: 重启 sshd + 隧道"
  start_sshd
  PUBLIC_IP="$(detect_public_ip)"
  case "$TUNNEL_MODE" in
    bore)      TUNNEL_RESULT="$(start_bore || true)" ;;
    localrun)  TUNNEL_RESULT="$(start_localrun || true)" ;;
    cloudflare) TUNNEL_RESULT="$(start_cloudflare || true)" ;;
    *)         TUNNEL_RESULT="" ;;
  esac
  exit 0
fi

start_sshd
persist
PUBLIC_IP="$(detect_public_ip)"

# 决定暴露方式
case "$TUNNEL_MODE" in
  direct)
    [[ -z "$PUBLIC_IP" ]] && PUBLIC_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
    print_conn "${PUBLIC_IP:-<容器公网IP>}" "$SSH_PORT" "直连模式: 请确保 $SSH_PORT 端口在容器外可达"
    ;;
  bore)
    BORE_PORT="$(start_bore || true)"
    if [[ -n "$BORE_PORT" ]]; then
      print_conn "bore.pub" "$BORE_PORT" "匿名免费隧道, 重启后端口会变化; 隧道日志: $HOME/.vps/bore.log"
    else
      warn "bore 隧道未就绪, 回退 localhost.run"
      LR="$(start_localrun || true)"
      print_conn "localhost.run" "${LR:-22}" "localrun 隧道地址见日志: $HOME/.vps/localrun.log"
    fi
    ;;
  localrun)
    LR="$(start_localrun || true)"
    print_conn "localhost.run" "${LR:-22}" "隧道地址见日志: $HOME/.vps/localrun.log"
    ;;
  cloudflare)
    CF="$(start_cloudflare || true)"
    print_conn "${CF:-<cf-url>}" "22" "Cloudflare quick tunnel; 客户端需 cloudflared 或浏览器访问该 https 地址"
    ;;
  none)
    print_conn "$PUBLIC_IP" "$SSH_PORT" "无隧道, 需自行保证网络可达"
    ;;
  auto|*)
    if [[ -n "$PUBLIC_IP" ]]; then
      BORE_PORT="$(start_bore || true)"
      if [[ -n "$BORE_PORT" ]]; then
        print_conn "bore.pub" "$BORE_PORT" "自动模式: 检测到公网 $PUBLIC_IP, 但优先用匿名隧道保底; 想直连请加 --direct"
      else
        print_conn "localhost.run" "22" "自动模式: 隧道日志见 $HOME/.vps/localrun.log"
      fi
    else
      BORE_PORT="$(start_bore || true)"
      if [[ -n "$BORE_PORT" ]]; then
        print_conn "bore.pub" "$BORE_PORT" "匿名免费隧道, 重启后端口会变化"
      else
        LR="$(start_localrun || true)"
        print_conn "localhost.run" "${LR:-22}" "隧道日志见 $HOME/.vps/localrun.log"
      fi
    fi
    ;;
esac
