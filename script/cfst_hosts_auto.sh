#!/usr/bin/env bash
# ------------------------------------------------------------------
# 用 XIU2/CloudflareSpeedTest 定期刷新 /etc/hosts：
#
#   对每个目标域名，从允许的 Cloudflare 地区（默认香港/新加坡/日本：
#   HKG,SIN,NRT,KIX）中测出平均延迟最低且零丢包的边缘 IP，然后写入
#   /etc/hosts 的受管区块。两个目标分别测速、分别选 IP。
#
# 默认目标配置 /etc/cfst-hosts.targets，每行一条（| 分隔）：
#
#   label|domain[,domain...]|https://测速地址/
#
# 测速地址必须能通过 Cloudflare 访问，并对 HEAD 请求返回 200/301/302。
# 典型配置：
#
#   api-tokenrouter|api.tokenrouter.com|https://api.tokenrouter.com/
#   cloudflare-tunnel|dsh.crtf.fun|https://dsh.crtf.fun/
#
# 安装为 systemd timer（每 6 小时执行一次）：
#   sudo bash script/install_cfst_hosts_auto.sh
#
# 手动执行：
#   sudo /usr/local/lib/cfst-hosts/update.sh
#
# 可用环境变量覆盖默认值（方便非 root 测试/临时运行）：
#   CFST_BIN CFST_IP_TXT CFST_TARGETS_FILE CFST_HOSTS_FILE
#   CFST_LOCK_FILE CFST_STATE_DIR CFST_ALLOWED_COLO CFST_ARGS
#   CFST_RUN_TIMEOUT
# ------------------------------------------------------------------
set -euo pipefail

CFST_BIN="${CFST_BIN:-/usr/local/lib/cfst-hosts/cfst}"
CFST_IP_TXT="${CFST_IP_TXT:-/usr/local/lib/cfst-hosts/ip.txt}"
TARGETS_FILE="${CFST_TARGETS_FILE:-/etc/cfst-hosts.targets}"
HOSTS_FILE="${CFST_HOSTS_FILE:-/etc/hosts}"
LOCK_FILE="${CFST_LOCK_FILE:-/run/cfst-hosts.lock}"
STATE_DIR="${CFST_STATE_DIR:-/var/lib/cfst-hosts}"
ALLOWED_COLO="${CFST_ALLOWED_COLO:-HKG,SIN,NRT,KIX}"
CFST_ARGS="${CFST_ARGS:--n 200 -t 4 -dd -tlr 0}"
CFST_RUN_TIMEOUT="${CFST_RUN_TIMEOUT:-900}"

BEGIN_MARK="# >>> cfst-hosts (managed) >>>"
END_MARK="# <<< cfst-hosts (managed) <<<"

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '[%s] 错误: %s\n' "$(date '+%F %T')" "$*" >&2; exit 1; }

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

[[ -x "$CFST_BIN" ]] || die "找不到可执行的 cfst: $CFST_BIN"
[[ -r "$CFST_IP_TXT" ]] || die "找不到 IP 段文件: $CFST_IP_TXT"
[[ -r "$TARGETS_FILE" ]] || die "找不到目标配置文件: $TARGETS_FILE"
[[ -f "$HOSTS_FILE" ]] || die "找不到 hosts 文件: $HOSTS_FILE"
[[ -n "$CFST_RUN_TIMEOUT" && "$CFST_RUN_TIMEOUT" =~ ^[0-9]+$ ]] \
  || die "CFST_RUN_TIMEOUT 必须是正整数秒: $CFST_RUN_TIMEOUT"

# -cfcolo 接受逗号分隔的大写地区代码。
ALLOWED_COLO="${ALLOWED_COLO//[[:space:]]/}"
ALLOWED_COLO="${ALLOWED_COLO^^}"
[[ "$ALLOWED_COLO" =~ ^[A-Z]{2,3}(,[A-Z]{2,3})*$ ]] \
  || die "地区代码格式错误（应类似 HKG,SIN,NRT,KIX）: $ALLOWED_COLO"

# 同一时刻只跑一个实例，避免定时任务和手动执行互相覆盖。
lock_dir="$(dirname "$LOCK_FILE")"
[[ -d "$lock_dir" ]] || mkdir -p "$lock_dir" 2>/dev/null \
  || die "锁文件目录不存在且无法创建: $lock_dir"
exec 9>"$LOCK_FILE" || die "无法打开锁文件: $LOCK_FILE"
flock -n 9 || { log "已有另一个更新实例在运行，跳过本次"; exit 0; }

# 解析目标配置。
declare -a target_labels=() target_domains=() target_urls=() all_domains=()
declare -A seen_labels=() seen_domains=()
line_no=0
while IFS='|' read -r raw_label raw_domains raw_url || [[ -n "${raw_label}${raw_domains}${raw_url}" ]]; do
  line_no=$((line_no + 1))
  label="$(trim "${raw_label%$'\r'}")"
  domains="$(trim "${raw_domains%$'\r'}")"
  url="$(trim "${raw_url%$'\r'}")"
  [[ -z "$label$domains$url" ]] && continue
  [[ "$label" == \#* ]] && continue

  [[ -n "$label" ]] || die "目标文件第 $line_no 行缺少 label"
  [[ "$label" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die "目标文件第 $line_no 行 label 非法: $label"
  [[ -z "${seen_labels[$label]:-}" ]] \
    || die "目标文件第 $line_no 行 label 重复: $label"
  seen_labels[$label]=1

  [[ -n "$domains" ]] || die "目标文件第 $line_no 行缺少域名"
  [[ "$url" =~ ^https://[^[:space:]|]+$ ]] \
    || die "目标文件第 $line_no 行测速地址必须是 https:// 开头且不含空白/竖线: $url"

  domains="${domains//,/ }"
  read -r -a group_domains <<< "$domains"
  (( ${#group_domains[@]} > 0 )) || die "目标文件第 $line_no 行没有有效域名"

  cleaned_domains=()
  for d in "${group_domains[@]}"; do
    d="${d,,}"
    [[ "$d" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]] \
      || die "目标文件第 $line_no 行域名非法: $d"
    [[ -z "${seen_domains[$d]:-}" ]] \
      || die "目标文件第 $line_no 行域名重复（多个目标不能映射同一域名）: $d"
    seen_domains[$d]=1
    cleaned_domains+=("$d")
    all_domains+=("$d")
  done

  target_labels+=("$label")
  target_domains+=("${cleaned_domains[*]}")
  target_urls+=("$url")
done < "$TARGETS_FILE"

(( ${#target_labels[@]} > 0 )) || die "目标文件中没有配置任何测速目标"

# 确保现有的受管区块标记成对出现，避免配置损坏时误删其它 hosts 内容。
marker_state="$(awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
  $0 == b { if (inblock) bad = 1; inblock = 1; bc++ }
  $0 == e { if (!inblock) bad = 1; inblock = 0; ec++ }
  END {
    if (bad || inblock || bc != ec || bc > 1) print "invalid"
    else if (bc == 1) print "ok"
    else print "none"
  }
' "$HOSTS_FILE")"
[[ "$marker_state" == "none" || "$marker_state" == "ok" ]] \
  || die "$HOSTS_FILE 中的 cfst-hosts 受管标记不完整或嵌套，已中止（未修改 hosts）"

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

declare -a chosen_ip=() chosen_colo=() chosen_delay=()

for i in "${!target_labels[@]}"; do
  label="${target_labels[$i]}"
  url="${target_urls[$i]}"
  result_csv="$workdir/${label}.csv"
  cfst_log="$workdir/${label}.log"

  log "开始测速: target=$label allowed_colo=$ALLOWED_COLO url=$url"
  set +e
  # CFST_ARGS 由管理员配置，按空白拆分为多个参数。
  # shellcheck disable=SC2086
  timeout --signal=TERM --kill-after=30 "$CFST_RUN_TIMEOUT" \
    "$CFST_BIN" -httping -cfcolo "$ALLOWED_COLO" -url "$url" \
    -f "$CFST_IP_TXT" -o "$result_csv" $CFST_ARGS \
    > "$cfst_log" 2>&1
  rc=$?
  set -e
  if (( rc != 0 )); then
    tail -n 20 "$cfst_log" >&2 || true
    die "target=$label 测速失败（exit=$rc），保留现有 hosts 不变"
  fi
  [[ -s "$result_csv" ]] || die "target=$label 没有生成测速结果，保留现有 hosts 不变"

  # CSV: IP,已发送,已接收,丢包率,平均延迟,下载速度(MB/s),地区码
  # 取允许地区、丢包率为 0、平均延迟最小的行（不依赖 CSV 当前排序）。
  best="$(awk -F, -v colos="$ALLOWED_COLO" '
    BEGIN {
      n = split(colos, c, ",")
      for (i = 1; i <= n; i++) allowed[c[i]] = 1
    }
    NR > 1 {
      gsub(/\r/, "", $0)
      if (NF < 7) next
      # 这里不用 {1,3} 区间量词：Ubuntu 默认的 mawk 不支持它。
      if ($1 !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
      if (!($7 in allowed)) next
      if (($4 + 0) > 0) next
      d = $5 + 0
      if (best == "" || d < best) {
        best = d
        ip = $1
        colo = $7
      }
    }
    END { if (ip != "") print ip "\t" best "\t" colo }
  ' "$result_csv")"

  if [[ -z "$best" ]]; then
    log "target=$label 在允许地区内没有找到零丢包 IP，结果文件前 5 行：" >&2
    head -n 5 "$result_csv" >&2 || true
    die "target=$label 无可用测速结果，保留现有 hosts 不变"
  fi

  IFS=$'\t' read -r best_ip best_delay best_colo <<< "$best"
  [[ "$best_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
    || die "target=$label 解析出的 IP 非法: $best_ip"
  chosen_ip+=("$best_ip")
  chosen_delay+=("$best_delay")
  chosen_colo+=("$best_colo")
  log "选中: target=$label ip=$best_ip colo=$best_colo latency_ms=$best_delay"
done

# 生成新的 hosts：删除旧受管区块，并删除区块外所有被管域名的旧映射，
# 其余内容原样保留。
hosts_new="$workdir/hosts.new"
awk -v begin="$BEGIN_MARK" -v end="$END_MARK" -v managed_list="${all_domains[*]}" '
  BEGIN {
    n = split(managed_list, d, " ")
    for (i = 1; i <= n; i++) managed[d[i]] = 1
    inblock = 0
  }
  {
    if ($0 == begin) { inblock = 1; next }
    if ($0 == end) { if (inblock) { inblock = 0; next } }
    if (inblock) next

    original = $0
    line = $0
    if (line ~ /^[[:space:]]*(#|$)/) { print original; next }

    sub(/#.*/, "", line)
    sub(/\r$/, "", line)
    sub(/^[[:space:]]+/, "", line)
    sub(/[[:space:]]+$/, "", line)
    m = split(line, f, /[[:space:]]+/)
    keep = 1
    for (i = 1; i <= m; i++) {
      h = tolower(f[i])
      if (h in managed) { keep = 0; break }
    }
    if (keep) print original
  }
' "$HOSTS_FILE" > "$hosts_new"

{
  printf '%s\n' "$BEGIN_MARK"
  for i in "${!target_labels[@]}"; do
    printf '# group=%s colo=%s latency_ms=%s\n' \
      "${target_labels[$i]}" "${chosen_colo[$i]}" "${chosen_delay[$i]}"
    printf '%s %s\n' "${chosen_ip[$i]}" "${target_domains[$i]}"
  done
  printf '%s\n' "$END_MARK"
} >> "$hosts_new"

install -d -m 755 "$STATE_DIR" || die "无法创建状态目录: $STATE_DIR"
if cmp -s "$hosts_new" "$HOSTS_FILE"; then
  log "$HOSTS_FILE 无变化"
else
  backup="$STATE_DIR/hosts.bak"
  cp -a "$HOSTS_FILE" "$backup" || die "无法备份 $HOSTS_FILE 到 $backup"
  if ! cat "$hosts_new" > "$HOSTS_FILE"; then
    cat "$backup" > "$HOSTS_FILE" 2>/dev/null || true
    die "写入 $HOSTS_FILE 失败，已尝试恢复备份 $backup"
  fi
  log "已更新 $HOSTS_FILE: ${all_domains[*]}"
fi

{
  printf 'updated=%s\n' "$(date '+%F %T')"
  for i in "${!target_labels[@]}"; do
    printf 'label=%s ip=%s colo=%s latency_ms=%s domains=%s\n' \
      "${target_labels[$i]}" "${chosen_ip[$i]}" "${chosen_colo[$i]}" \
      "${chosen_delay[$i]}" "${target_domains[$i]}"
  done
} > "$STATE_DIR/current" 2>/dev/null || log "警告: 无法写入状态文件 $STATE_DIR/current"

# 写后自检。getent 可能受本地缓存影响，这里只记录，不影响结果。
if command -v getent >/dev/null 2>&1; then
  for i in "${!target_labels[@]}"; do
    for d in ${target_domains[$i]}; do
      got="$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR == 1 { print $1 }')"
      log "解析自检 $d -> ${got:-<无结果>}"
      [[ "$got" == "${chosen_ip[$i]}" ]] \
        || log "警告: $d 当前解析结果与刚写入的 IP 不一致（可能有 DNS 缓存）"
    done
  done
fi

log "完成"
