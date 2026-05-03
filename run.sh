#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# OCI / 普通 VPS 多功能脚本
# 默认：SSH 端口 7628，DD 系统时使用密码登录，不自动设置密钥
# 菜单：
#   1) DD 系统：Debian 12 / Ubuntu 24.04 / 自定义
#   2) 设置 SSH 密钥登录
#   3) 安装常用软件和环境
#   4) 运行 BBR/TCP 优化脚本
#   5) 系统基础优化
#   6) DD 后初始化全套：3 + 5 + 4
#
# 命令行：
#   bash run.sh menu
#   bash run.sh dd
#   bash run.sh key
#   bash run.sh tools
#   bash run.sh bbr
#   bash run.sh optimize
#   bash run.sh init
# ============================================================

DEFAULT_SSH_PORT="${SSH_PORT:-7628}"
REINSTALL_URL="${REINSTALL_URL:-https://raw.githubusercontent.com/bin456789/reinstall/main/reinstall.sh}"
BBR_URL="${BBR_URL:-https://raw.githubusercontent.com/naiyou888/cf2dns/refs/heads/master/landing-bbr-auto.sh}"

export DEBIAN_FRONTEND=noninteractive

red() { echo -e "\033[31m$*\033[0m"; }
green() { echo -e "\033[32m$*\033[0m"; }
yellow() { echo -e "\033[33m$*\033[0m"; }
blue() { echo -e "\033[36m$*\033[0m"; }

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    red "请用 root 运行：sudo -i 后再执行脚本"
    exit 1
  fi
}

pause() {
  echo
  read -r -p "按回车返回菜单..." _ || true
}

detect_os() {
  if [[ -r /etc/os-release ]]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VERSION="${VERSION_ID:-unknown}"
  else
    OS_ID="unknown"
    OS_VERSION="unknown"
  fi
}

ensure_base_tools() {
  if command -v apt >/dev/null 2>&1; then
    apt update
    apt install -y curl wget ca-certificates
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y curl wget ca-certificates
  elif command -v yum >/dev/null 2>&1; then
    yum install -y curl wget ca-certificates
  else
    red "未识别包管理器，仅支持 apt/dnf/yum。"
    exit 1
  fi
}

read_password_twice() {
  local p1 p2
  while true; do
    read -r -s -p "请输入新系统 root 密码: " p1
    echo
    read -r -s -p "请再次输入 root 密码: " p2
    echo
    if [[ -z "$p1" ]]; then
      red "密码不能为空。"
    elif [[ "$p1" != "$p2" ]]; then
      red "两次密码不一致，请重试。"
    else
      ROOT_PASSWORD_INPUT="$p1"
      break
    fi
  done
}

confirm_destroy_disk() {
  echo
  red "警告：DD/重装系统会清空当前服务器硬盘数据。"
  yellow "确认你已经备份数据，并且 OCI 安全列表/NSG 已放行 SSH 端口。"
  echo
  read -r -p "继续请输入 YES: " confirm
  if [[ "$confirm" != "YES" ]]; then
    yellow "已取消。"
    return 1
  fi
}

download_reinstall() {
  ensure_base_tools
  curl -fL -o /tmp/reinstall.sh "$REINSTALL_URL" || wget -O /tmp/reinstall.sh "$REINSTALL_URL"
  chmod +x /tmp/reinstall.sh
}

dd_system() {
  require_root

  echo
  blue "========== 1) DD 系统 =========="
  echo "默认不设置密钥登录，只设置 root 密码和 SSH 端口。"
  echo
  echo "1) Debian 12"
  echo "2) Ubuntu 24.04"
  echo "3) 自定义 Debian 版本"
  echo "4) 自定义 Ubuntu 版本"
  echo "0) 返回"
  echo
  read -r -p "请选择系统: " sys_choice

  local distro version
  case "$sys_choice" in
    1) distro="debian"; version="12" ;;
    2) distro="ubuntu"; version="24.04" ;;
    3)
      distro="debian"
      read -r -p "输入 Debian 版本，例如 11 / 12 / 13: " version
      ;;
    4)
      distro="ubuntu"
      read -r -p "输入 Ubuntu 版本，例如 22.04 / 24.04: " version
      ;;
    0) return 0 ;;
    *) red "无效选择"; return 1 ;;
  esac

  local ssh_port
  read -r -p "请输入新系统 SSH 端口 [默认 ${DEFAULT_SSH_PORT}]: " ssh_port
  ssh_port="${ssh_port:-$DEFAULT_SSH_PORT}"

  local root_pass="${ROOT_PASSWORD:-}"
  if [[ -z "$root_pass" ]]; then
    read_password_twice
    root_pass="$ROOT_PASSWORD_INPUT"
  fi

  confirm_destroy_disk || return 0

  yellow "即将 DD：${distro} ${version}"
  yellow "SSH 端口：${ssh_port}"
  yellow "登录方式：root 密码登录，不设置密钥"
  echo

  download_reinstall

  bash /tmp/reinstall.sh "$distro" "$version" \
    --password "$root_pass" \
    --ssh-port "$ssh_port"
}

setup_ssh_key() {
  require_root

  echo
  blue "========== 2) 设置 SSH 密钥登录 =========="
  echo "这个步骤只给当前系统设置 authorized_keys，不会 DD。"
  echo
  read -r -p "设置哪个用户的密钥？[默认 root]: " target_user
  target_user="${target_user:-root}"

  local home_dir
  if [[ "$target_user" == "root" ]]; then
    home_dir="/root"
  else
    home_dir="$(getent passwd "$target_user" | cut -d: -f6 || true)"
    if [[ -z "$home_dir" ]]; then
      red "用户不存在：$target_user"
      return 1
    fi
  fi

  echo
  echo "请选择公钥来源："
  echo "1) 手动粘贴一行公钥"
  echo "2) 从 URL 下载公钥"
  echo "3) 从本机文件读取公钥"
  echo "0) 返回"
  echo
  read -r -p "请选择: " key_source

  local pubkey=""
  case "$key_source" in
    1)
      echo "请粘贴公钥，一般以 ssh-ed25519 或 ssh-rsa 开头："
      read -r pubkey
      ;;
    2)
      read -r -p "输入公钥 URL: " pubkey_url
      ensure_base_tools
      pubkey="$(curl -fsSL "$pubkey_url")"
      ;;
    3)
      read -r -p "输入公钥文件路径，例如 /root/id_deploy.pub: " pubkey_file
      if [[ ! -f "$pubkey_file" ]]; then
        red "文件不存在：$pubkey_file"
        return 1
      fi
      pubkey="$(cat "$pubkey_file")"
      ;;
    0) return 0 ;;
    *) red "无效选择"; return 1 ;;
  esac

  if ! echo "$pubkey" | grep -Eq '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-|sk-ssh-|sk-ecdsa-) '; then
    red "看起来不是有效 OpenSSH 公钥，已取消。"
    return 1
  fi

  install -d -m 700 "$home_dir/.ssh"
  touch "$home_dir/.ssh/authorized_keys"
  chmod 600 "$home_dir/.ssh/authorized_keys"

  if grep -qxF "$pubkey" "$home_dir/.ssh/authorized_keys"; then
    yellow "公钥已存在，不重复添加。"
  else
    echo "$pubkey" >> "$home_dir/.ssh/authorized_keys"
    green "公钥已添加到 $home_dir/.ssh/authorized_keys"
  fi

  chown -R "$target_user:$target_user" "$home_dir/.ssh" 2>/dev/null || true

  echo
  read -r -p "是否禁止密码登录，只允许密钥登录？[y/N]: " disable_password
  mkdir -p /etc/ssh/sshd_config.d

  if [[ "$disable_password" =~ ^[Yy]$ ]]; then
    cat > /etc/ssh/sshd_config.d/98-key-login.conf <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
EOF
    yellow "已设置为禁止密码登录。请先开一个新窗口测试密钥能否登录，再关闭当前窗口。"
  else
    cat > /etc/ssh/sshd_config.d/98-key-login.conf <<'EOF'
PubkeyAuthentication yes
PasswordAuthentication yes
EOF
    yellow "已开启密钥登录，同时保留密码登录。"
  fi

  systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || service ssh restart 2>/dev/null || true
  green "SSH 配置已重载。"
}

install_common_tools() {
  require_root

  echo
  blue "========== 3) 安装常用软件和环境 =========="
  detect_os
  yellow "当前系统：${OS_ID} ${OS_VERSION}"

  if ! command -v apt >/dev/null 2>&1; then
    red "此安装清单主要适配 Debian/Ubuntu 的 apt 系统。"
    return 1
  fi

  apt update
  apt full-upgrade -y

  apt install -y \
    curl wget ca-certificates gnupg lsb-release apt-transport-https \
    vim nano sudo ufw fail2ban \
    unzip zip tar xz-utils zstd gzip bzip2 \
    htop iftop iotop nload ncdu tree lsof \
    net-tools iproute2 dnsutils traceroute mtr-tiny iputils-ping tcpdump \
    socat cron bash-completion tmux screen \
    git jq rsync rclone fuse3 \
    python3 python3-pip python3-venv python3-dev \
    build-essential make gcc g++ pkg-config \
    chrony locales unattended-upgrades kmod procps openssh-server

  systemctl enable --now cron 2>/dev/null || true
  systemctl enable --now chrony 2>/dev/null || true
  systemctl enable --now fail2ban 2>/dev/null || true

  green "常用软件和环境安装完成。"
}

run_bbr_script() {
  require_root

  echo
  blue "========== 4) 运行 BBR/TCP 优化脚本 =========="
  yellow "即将运行你的优化脚本："
  echo "$BBR_URL"
  echo
  read -r -p "确认运行？[y/N]: " confirm
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    yellow "已取消。"
    return 0
  fi

  ensure_base_tools
  curl -fsSL "$BBR_URL" | sudo bash
}

basic_optimize() {
  require_root

  echo
  blue "========== 5) 系统基础优化 =========="

  local ssh_port
  read -r -p "请输入当前 SSH 端口 [默认 ${DEFAULT_SSH_PORT}]: " ssh_port
  ssh_port="${ssh_port:-$DEFAULT_SSH_PORT}"

  if command -v timedatectl >/dev/null 2>&1; then
    timedatectl set-timezone "${TZ:-Asia/Singapore}" || true
  fi

  if command -v locale-gen >/dev/null 2>&1; then
    sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen 2>/dev/null || true
    sed -i 's/^# *zh_CN.UTF-8 UTF-8/zh_CN.UTF-8 UTF-8/' /etc/locale.gen 2>/dev/null || true
    locale-gen || true
    update-locale LANG=en_US.UTF-8 || true
  fi

  mkdir -p /etc/ssh/sshd_config.d
  cat > /etc/ssh/sshd_config.d/99-port.conf <<EOF
Port ${ssh_port}
PermitRootLogin yes
PubkeyAuthentication yes
PasswordAuthentication yes
EOF
  systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || service ssh restart 2>/dev/null || true

  cat > /etc/sysctl.d/99-vps-basic.conf <<'EOF'
fs.file-max = 1048576
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 250000
net.ipv4.ip_local_port_range = 1024 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_keepalive_time = 600
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
  sysctl --system >/dev/null 2>&1 || true

  cat > /etc/security/limits.d/99-vps-basic.conf <<'EOF'
* soft nofile 1048576
* hard nofile 1048576
root soft nofile 1048576
root hard nofile 1048576
EOF

  if command -v ufw >/dev/null 2>&1; then
    ufw allow "${ssh_port}/tcp" || true
    ufw allow 80/tcp || true
    ufw allow 443/tcp || true
    ufw --force enable || true
  fi

  if command -v fail2ban-client >/dev/null 2>&1; then
    cat > /etc/fail2ban/jail.d/sshd.local <<EOF
[sshd]
enabled = true
port = ${ssh_port}
filter = sshd
logpath = %(sshd_log)s
maxretry = 5
findtime = 10m
bantime = 1h
EOF
    systemctl enable --now fail2ban 2>/dev/null || true
    systemctl restart fail2ban 2>/dev/null || true
  fi

  green "系统基础优化完成。当前 SSH 端口：${ssh_port}"
  yellow "如果是 OCI，记得后台安全列表/NSG 也要放行 ${ssh_port}/TCP。"
}

init_all() {
  install_common_tools
  basic_optimize
  run_bbr_script
  green "DD 后初始化全套完成。"
}

show_info() {
  echo
  blue "========== 当前信息 =========="
  detect_os
  echo "系统：${OS_ID:-unknown} ${OS_VERSION:-unknown}"
  echo "架构：$(uname -m)"
  echo "内核：$(uname -r)"
  echo "默认 SSH 端口：${DEFAULT_SSH_PORT}"
  echo
}

menu() {
  require_root
  while true; do
    clear || true
    show_info
    echo "========== VPS 多功能脚本 =========="
    echo "1) DD 系统：Debian 12 / Ubuntu 24.04 / 自定义；默认密码登录 + 7628 端口"
    echo "2) 设置 SSH 密钥登录：可选，支持粘贴公钥/URL/文件"
    echo "3) 安装常用软件和环境"
    echo "4) 运行 BBR/TCP 优化脚本"
    echo "5) 系统基础优化：SSH 端口、防火墙、fail2ban、时区、sysctl"
    echo "6) DD 后初始化全套：3 + 5 + 4"
    echo "0) 退出"
    echo
    read -r -p "请输入选项 [0-6]: " choice
    case "$choice" in
      1) dd_system; pause ;;
      2) setup_ssh_key; pause ;;
      3) install_common_tools; pause ;;
      4) run_bbr_script; pause ;;
      5) basic_optimize; pause ;;
      6) init_all; pause ;;
      0) exit 0 ;;
      *) red "无效选择"; sleep 1 ;;
    esac
  done
}

usage() {
  cat <<EOF
用法：
  bash run.sh menu       # 菜单模式
  bash run.sh dd         # DD 系统
  bash run.sh key        # 设置 SSH 密钥登录
  bash run.sh tools      # 安装常用软件和环境
  bash run.sh bbr        # 运行 BBR/TCP 优化脚本
  bash run.sh optimize   # 系统基础优化
  bash run.sh init       # DD 后初始化全套：tools + optimize + bbr

环境变量：
  SSH_PORT=7628
  ROOT_PASSWORD='你的root密码'
  REINSTALL_URL='reinstall.sh地址'
  BBR_URL='BBR脚本地址'

示例：
  curl -fsSL https://raw.githubusercontent.com/你的用户名/你的仓库/main/run.sh | sudo bash

  curl -fsSL https://raw.githubusercontent.com/你的用户名/你的仓库/main/run.sh | sudo SSH_PORT=7628 bash -s -- menu

  curl -fsSL https://raw.githubusercontent.com/你的用户名/你的仓库/main/run.sh | sudo ROOT_PASSWORD='密码' SSH_PORT=7628 bash -s -- dd
EOF
}

main() {
  local cmd="${1:-menu}"
  case "$cmd" in
    menu) menu ;;
    dd) dd_system ;;
    key) setup_ssh_key ;;
    tools) install_common_tools ;;
    bbr) run_bbr_script ;;
    optimize) basic_optimize ;;
    init) init_all ;;
    help|-h|--help) usage ;;
    *) red "未知命令：$cmd"; usage; exit 1 ;;
  esac
}

main "$@"
