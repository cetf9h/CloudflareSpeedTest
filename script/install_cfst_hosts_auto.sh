#!/usr/bin/env bash
# ------------------------------------------------------------------
# 安装 cfst-hosts：
#   1. 安装 cfst 二进制、IP 段和更新脚本到 /usr/local/lib/cfst-hosts/
#   2. 写入目标配置 /etc/cfst-hosts.targets（如已存在则保留）
#   3. 安装 systemd timer（无 systemd 时回退 /etc/cron.d），每 6 小时执行
#   4. 立即执行一次测速并更新 /etc/hosts（测速无结果时自动重试一次）
#
# 用法：
#   sudo bash script/install_cfst_hosts_auto.sh
#
# 注意：会修改 /etc/hosts。受管区块标记：
#   # >>> cfst-hosts (managed) >>> ... # <<< cfst-hosts (managed) <<<
# 修改目标域名/测速地址：编辑 /etc/cfst-hosts.targets 后重新运行
#   sudo /usr/local/lib/cfst-hosts/update.sh
#
# 注意：cloudflared 在启动时读取 region1/2.v2.argotunnel.com，
# 运行中的 cloudflared 不会自动重新读取 hosts；需要时手动执行：
#   sudo systemctl restart cloudflared
# ------------------------------------------------------------------
set -euo pipefail

if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
  echo "需要 root 权限，请使用：sudo bash $0" >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_DIR="/usr/local/lib/cfst-hosts"
CONF_FILE="/etc/cfst-hosts.targets"
SERVICE_FILE="/etc/systemd/system/cfst-hosts.service"
TIMER_FILE="/etc/systemd/system/cfst-hosts.timer"
CFST_VERSION="${CFST_VERSION:-v2.3.5}"

install -d -m 755 "$INSTALL_DIR"

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

# 1. cfst：优先使用仓库内已下载的；否则从 GitHub Release 下载。
src_cfst=""
src_ip=""
for cand in "$REPO_DIR/bin/cfst" "$REPO_DIR/cfst" "$REPO_DIR/Releases/cfst"; do
  if [[ -x "$cand" ]]; then
    src_cfst="$cand"
    break
  fi
done
for cand in "$REPO_DIR/bin/ip.txt" "$REPO_DIR/ip.txt"; do
  if [[ -r "$cand" ]]; then
    src_ip="$cand"
    break
  fi
done

if [[ -z "$src_cfst" || -z "$src_ip" ]]; then
  case "$(uname -m)" in
    x86_64|amd64) asset_arch="amd64" ;;
    aarch64|arm64) asset_arch="arm64" ;;
    aarch32|armv7l|armv6l) asset_arch="arm" ;;
    *) echo "不支持的 CPU 架构: $(uname -m)，请手动准备 cfst 放到 $REPO_DIR/bin/" >&2; exit 1 ;;
  esac
  echo "本地未找到 cfst/ip.txt，正在下载 CloudflareSpeedTest ${CFST_VERSION} (${asset_arch}) ..."
  curl -fSL --retry 3 --connect-timeout 15 --max-time 300 \
    -o "$tmpdir/cfst.tar.gz" \
    "https://github.com/XIU2/CloudflareSpeedTest/releases/download/${CFST_VERSION}/cfst_linux_${asset_arch}.tar.gz"
  tar -xzf "$tmpdir/cfst.tar.gz" -C "$tmpdir"
  src_cfst="$tmpdir/cfst_linux_${asset_arch}/cfst"
  src_ip="$tmpdir/cfst_linux_${asset_arch}/ip.txt"
fi

[[ -x "$src_cfst" ]] || { echo "cfst 不可执行: $src_cfst" >&2; exit 1; }
[[ -r "$src_ip" ]] || { echo "缺少 ip.txt: $src_ip" >&2; exit 1; }

install -m 755 "$src_cfst" "$INSTALL_DIR/cfst"
install -m 644 "$src_ip" "$INSTALL_DIR/ip.txt"
install -m 755 "$SCRIPT_DIR/cfst_hosts_auto.sh" "$INSTALL_DIR/update.sh"

# 2. 目标配置：已存在则保留，避免覆盖用户改过的域名/测速地址。
if [[ ! -f "$CONF_FILE" ]]; then
  cat > "$CONF_FILE" <<'EOF'
# cfst-hosts 目标配置
# 每行一条：label|domain[,domain...]|spec
# spec 为 https://测速地址 或 tcp://IPv4/CIDR:PORT。
# HTTP 模式的测速地址必须走 Cloudflare，且对 HEAD 请求返回 200/301/302。
#
# 1) 本地到 api.tokenrouter.com 的 Cloudflare 边缘节点（按地区优先）
api-tokenrouter|api.tokenrouter.com|https://api.tokenrouter.com/
#
# 2) cloudflared 出站连接 Cloudflare Tunnel 的边缘节点
#    region1/region2 是 cloudflared 通过 SRV 发现的隧道节点域名。
#    这里扫描对应的 /24，按 TCP 7844 延迟选出最快的 4 个 IP。
tunnel-region1|region1.v2.argotunnel.com|tcp://198.41.192.0/24:7844
tunnel-region2|region2.v2.argotunnel.com|tcp://198.41.200.0/24:7844
EOF
  chmod 644 "$CONF_FILE"
  echo "已写入目标配置 $CONF_FILE"
else
  echo "保留已有目标配置 $CONF_FILE"
fi

# 3. 定时调度：优先 systemd timer，否则回退 cron。
if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
  cat > "$SERVICE_FILE" <<'EOF'
[Unit]
Description=Update /etc/hosts with fastest Cloudflare edges via CloudflareSpeedTest
Documentation=https://github.com/XIU2/CloudflareSpeedTest
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
Environment=CFST_ALLOWED_COLO=HKG,SIN,NRT,KIX
Environment=CFST_RUN_TIMEOUT=900
Environment=CFST_TCP_TOP_N=4
Environment=CFST_ATTEMPTS=2
ExecStart=/usr/local/lib/cfst-hosts/update.sh
TimeoutStartSec=45min
Nice=10
EOF
  cat > "$TIMER_FILE" <<'EOF'
[Unit]
Description=Refresh /etc/hosts via CloudflareSpeedTest every 6 hours

[Timer]
OnCalendar=*-*-* 00,06,12,18:17:00
RandomizedDelaySec=5min
Persistent=true
Unit=cfst-hosts.service

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now cfst-hosts.timer
  echo "已启用 systemd 定时器 cfst-hosts.timer（每天 00/06/12/18 点 17 分以后，随机延迟最多 5 分钟）"
else
  cat > /etc/cron.d/cfst-hosts <<'EOF'
# Refresh /etc/hosts via CloudflareSpeedTest every 6 hours
17 */6 * * * root /usr/local/lib/cfst-hosts/update.sh >> /var/log/cfst-hosts.log 2>&1
EOF
  chmod 644 /etc/cron.d/cfst-hosts
  echo "已写入 /etc/cron.d/cfst-hosts（cron 每 6 小时执行）"
fi

# 4. 立即执行一次。
echo "首次执行测速并更新 hosts（默认三个目标通常需要 1~3 分钟）..."
if "$INSTALL_DIR/update.sh"; then
  echo
  echo "首次更新成功。当前受管区块："
  awk '/^# >>> cfst-hosts \(managed\) >>>$/{f=1} f{print} /^# <<< cfst-hosts \(managed\) <<<$/{f=0}' /etc/hosts
  echo
  echo "提示：运行中的 cloudflared 不会自动重新读取 hosts；"
  echo "      要让隧道立即使用新的 region1/2 节点，请执行：sudo systemctl restart cloudflared"
else
  echo "首次更新失败：未修改 /etc/hosts。可稍后重试：sudo $INSTALL_DIR/update.sh" >&2
  exit 1
fi
