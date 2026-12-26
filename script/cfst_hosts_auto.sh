#!/usr/bin/env bash
# ------------------------------------------------------------------
# 用 XIU2/CloudflareSpeedTest 定期刷新 /etc/hosts 的受管区块。
#
# 目标配置 /etc/cfst-hosts.targets，每行一条（| 分隔）：
#
#   label|domain[,domain...]|spec
#
# spec 有两种：
#
#   https://...         HTTPing 模式。测速地址必须能通过 Cloudflare
#                       访问，并对 HEAD 请求返回 200/301/302。只选择
#                       cf-ray 地区码在 CFST_ALLOWED_COLO 内的 IP，
#                       每个目标写入延迟最低的一个 IP。
#   tcp://CIDR:PORT     TCPing 模式。对 CIDR 内所有 IPv4 地址的该端口
#                       做 TCP 延迟测速，每个目标写入延迟最低的
#                       CFST_TCP_TOP_N 个 IP（默认 4 个）。TCP 模式
#                       没有 cf-ray 信息，不能按地区码过滤。
#
# 默认配置示例：
#
#   api-tokenrouter|api.tokenrouter.com|https://api.tokenrouter.com/
#   tunnel-region1|region1.v2.argotunnel.com|tcp://198.41.192.0/24:7844
#   tunnel-region2|region2.v2.argotunnel.com|tcp://198.41.200.0/24:7844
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
#   CFST_RUN_TIMEOUT CFST_TCP_TOP_N CFST_ATTEMPTS CFST_RETRY_DELAY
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
CFST_TCP_TOP_N="${CFST_TCP_TOP_N:-4}"
CFST_ATTEMPTS="${CFST_ATTEMPTS:-2}"
CFST_RETRY_DELAY="${CFST_RETRY_DELAY:-20}"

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
[[ "$CFST_TCP_TOP_N" =~ ^[0-9]+$ ]] && (( CFST_TCP_TOP_N >= 1 && CFST_TCP_TOP_N <= 20 )) \
  || die "CFST_TCP_TOP_N 必须是 1~20 的整数: $CFST_TCP_TOP_N"
[[ "$CFST_ATTEMPTS" =~ ^[0-9]+$ ]] && (( CFST_ATTEMPTS >= 1 && CFST_ATTEMPTS <= 5 )) \
  || die "CFST_ATTEMPTS 必须是 1~5 的整数: $CFST_ATTEMPTS"
[[ "$CFST_RETRY_DELAY" =~ ^[0-9]+$ ]] && (( CFST_RETRY_DELAY >= 0 && CFST_RETRY_DELAY <= 600 )) \
  || die "CFST_RETRY_DELAY 必须是 0~600 的整数秒: $CFST_RETRY_DELAY"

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
declare -a target_labels=() target_domains=() target_specs=() \
  target_modes=() target_ports=() target_cidrs=() all_domains=()
declare -A seen_labels=() seen_domains=()
line_no=0
while IFS='|' read -r raw_label raw_domains raw_spec || [[ -n "${raw_label}${raw_domains}${raw_spec}" ]]; do
  line_no=$((line_no + 1))
  label="$(trim "${raw_label%$'\r'}")"
  domains="$(trim "${raw_domains%$'\r'}")"
  spec="$(trim "${raw_spec%$'\r'}")"
  [[ -z "$label$domains$spec" ]] && continue
  [[ "$label" == \#* ]] && continue

  [[ -n "$label" ]] || die "目标文件第 $line_no 行缺少 label"
  [[ "$label" =~ ^[A-Za-z0-9._-]+$ ]] \
    || die "目标文件第 $line_no 行 label 非法: $label"
  [[ -z "${seen_labels[$label]:-}" ]] \
    || die "目标文件第 $line_no 行 label 重复: $label"
  seen_labels[$label]=1

  [[ -n "$domains" ]] || die "目标文件第 $line_no 行缺少域名"
  domains="${domains//,/ }"
  read -r -a group_domains <<< "$domains"
  (( ${#group_domains[@]} > 0 )) || die "目标文件第 $line_no 行没有有效域名"

  mode="http"
  port=""
  cidr=""
  if [[ "$spec" == tcp://* ]]; then
    mode="tcp"
    [[ "$spec" =~ ^tcp://([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)/([0-9]{1,2}):([0-9]{1,5})$ ]] \
      || die "目标文件第 $line_no 行 TCP 测速地址格式应为 tcp://IPv4/CIDR:PORT: $spec"
    cidr_ip="${BASH_REMATCH[1]}"
    prefix=$((10#${BASH_REMATCH[2]}))
    port=$((10#${BASH_REMATCH[3]}))
    (( prefix >= 24 && prefix <= 32 )) \
      || die "目标文件第 $line_no 行 TCP 模式的 CIDR 前缀只支持 /24~/32: $spec"
    (( port >= 1 && port <= 65535 )) \
      || die "目标文件第 $line_no 行端口超出范围: $port"
    cidr="${cidr_ip}/${prefix}"
  else
    [[ "$spec" =~ ^https://[^[:space:]|]+$ ]] \
      || die "目标文件第 $line_no 行 spec 必须是 https:// 或 tcp:// 开头: $spec"
  fi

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
  target_specs+=("$spec")
  target_modes+=("$mode")
  target_ports+=("$port")
  target_cidrs+=("$cidr")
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

declare -a chosen_ips=() chosen_colo=() chosen_delay=()

for i in "${!target_labels[@]}"; do
  label="${target_labels[$i]}"
  domains_spec="${target_domains[$i]}"
  spec="${target_specs[$i]}"
  mode="${target_modes[$i]}"
  port="${target_ports[$i]}"
  cidr="${target_cidrs[$i]}"
  result_csv="$workdir/${label}.csv"
  cfst_log="$workdir/${label}.log"
  filtered="$workdir/${label}.filtered"

  want=1
  [[ "$mode" == "tcp" ]] && want="$CFST_TCP_TOP_N"

  attempt=1
  while true; do
    rm -f "$result_csv" "$filtered"

    if [[ "$mode" == "http" ]]; then
      log "开始测速 (http, 第 $attempt/$CFST_ATTEMPTS 次): target=$label allowed_colo=$ALLOWED_COLO url=$spec"
      set +e
      # CFST_ARGS 由管理员配置，按空白拆分为多个参数。
      # shellcheck disable=SC2086
      timeout --signal=TERM --kill-after=30 "$CFST_RUN_TIMEOUT" \
        "$CFST_BIN" -httping -cfcolo "$ALLOWED_COLO" -url "$spec" \
        -f "$CFST_IP_TXT" -o "$result_csv" $CFST_ARGS \
        > "$cfst_log" 2>&1
      rc=$?
      set -e
    else
      log "开始测速 (tcp, 第 $attempt/$CFST_ATTEMPTS 次): target=$label port=$port candidates=$cidr"
      set +e
      # shellcheck disable=SC2086
      timeout --signal=TERM --kill-after=30 "$CFST_RUN_TIMEOUT" \
        "$CFST_BIN" -ip "$cidr" -allip -tp "$port" \
        -o "$result_csv" $CFST_ARGS \
        > "$cfst_log" 2>&1
      rc=$?
      set -e
    fi

    if (( rc != 0 )); then
      tail -n 20 "$cfst_log" >&2 || true
      die "target=$label 测速失败（exit=$rc），保留现有 hosts 不变"
    fi

    if [[ ! -s "$result_csv" ]]; then
      if (( attempt < CFST_ATTEMPTS )); then
        log "警告: target=$label 第 $attempt 次没有生成测速结果，${CFST_RETRY_DELAY}s 后重试"
        sleep "$CFST_RETRY_DELAY"
        attempt=$((attempt + 1))
        continue
      fi
      tail -n 20 "$cfst_log" >&2 || true
      die "target=$label 没有生成测速结果（已尝试 $attempt 次），保留现有 hosts 不变"
    fi

    # CSV: IP,已发送,已接收,丢包率,平均延迟,下载速度(MB/s),地区码
    # 只保留有效 IPv4、丢包率为 0 的行；HTTP 模式还要限制 cf-ray 地区码。
    if [[ "$mode" == "http" ]]; then
      awk -F, -v colos="$ALLOWED_COLO" '
        BEGIN {
          n = split(colos, c, ",")
          for (i = 1; i <= n; i++) allowed[c[i]] = 1
        }
        NR > 1 {
          if (NF < 7) next
          sub(/\r$/, "", $7)
          sub(/\r$/, "", $1)
          # 不用 {1,3} 区间量词：Ubuntu 默认的 mawk 不支持它。
          if ($1 !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
          if (!($7 in allowed)) next
          if (($4 + 0) > 0) next
          print $1 "\t" $5 "\t" $7
        }
      ' "$result_csv" > "$filtered"
    else
      awk -F, '
        NR > 1 {
          if (NF < 7) next
          sub(/\r$/, "", $7)
          sub(/\r$/, "", $1)
          if ($1 !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
          if (($4 + 0) > 0) next
          print $1 "\t" $5 "\t" $7
        }
      ' "$result_csv" > "$filtered"
    fi

    if [[ -s "$filtered" ]]; then
      break
    fi

    if (( attempt < CFST_ATTEMPTS )); then
      log "警告: target=$label 第 $attempt 次没有找到符合条件的零丢包 IP，${CFST_RETRY_DELAY}s 后重试"
      sleep "$CFST_RETRY_DELAY"
      attempt=$((attempt + 1))
      continue
    fi
    log "target=$label 没有找到符合条件的零丢包 IP，结果文件前 5 行：" >&2
    head -n 5 "$result_csv" >&2 || true
    die "target=$label 无可用测速结果（已尝试 $attempt 次），保留现有 hosts 不变"
  done

  LC_ALL=C sort -t $'\t' -k2,2g -o "$filtered" "$filtered"
  mapfile -t picked_rows < <(head -n "$want" "$filtered")
  (( ${#picked_rows[@]} > 0 )) || die "target=$label 没有选出任何 IP，保留现有 hosts 不变"

  picked_ips=()
  best_delay=""
  best_colo=""
  for row in "${picked_rows[@]}"; do
    IFS=$'\t' read -r ip delay colo <<< "$row"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
      || die "target=$label 解析出的 IP 非法: $ip"
    picked_ips+=("$ip")
    if [[ -z "$best_delay" ]]; then
      best_delay="$delay"
      best_colo="$colo"
    fi
    log "  候选: target=$label ip=$ip latency_ms=$delay colo=${colo:-N/A}"
  done

  if [[ "$mode" == "tcp" ]] && (( ${#picked_ips[@]} < want )); then
    log "警告: target=$label 只找到 ${#picked_ips[@]} 个可用 IP（期望 $want 个）"
  fi

  chosen_ips+=("${picked_ips[*]}")
  chosen_delay+=("$best_delay")
  chosen_colo+=("$best_colo")

  if [[ "$mode" == "http" ]]; then
    log "选中: target=$label ip=${picked_ips[0]} colo=$best_colo latency_ms=$best_delay"
  else
    log "选中: target=$label port=$port ips=${picked_ips[*]} best_latency_ms=$best_delay"
  fi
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
    if [[ "${target_modes[$i]}" == "http" ]]; then
      printf '# group=%s mode=http colo=%s latency_ms=%s\n' \
        "${target_labels[$i]}" "${chosen_colo[$i]}" "${chosen_delay[$i]}"
    else
      printf '# group=%s mode=tcp port=%s source=%s best_latency_ms=%s\n' \
        "${target_labels[$i]}" "${target_ports[$i]}" "${target_cidrs[$i]}" \
        "${chosen_delay[$i]}"
    fi
    for ip in ${chosen_ips[$i]}; do
      printf '%s %s\n' "$ip" "${target_domains[$i]}"
    done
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
    if [[ "${target_modes[$i]}" == "http" ]]; then
      printf 'label=%s mode=http ip=%s colo=%s latency_ms=%s domains=%s\n' \
        "${target_labels[$i]}" "${chosen_ips[$i]}" "${chosen_colo[$i]}" \
        "${chosen_delay[$i]}" "${target_domains[$i]}"
    else
      printf 'label=%s mode=tcp port=%s best_latency_ms=%s ips=%s domains=%s\n' \
        "${target_labels[$i]}" "${target_ports[$i]}" "${chosen_delay[$i]}" \
        "${chosen_ips[$i]// /,}" "${target_domains[$i]}"
    fi
  done
} > "$STATE_DIR/current" 2>/dev/null || log "警告: 无法写入状态文件 $STATE_DIR/current"

# 写后自检。getent 可能受本地缓存影响，这里只记录，不影响结果。
if command -v getent >/dev/null 2>&1; then
  for i in "${!target_labels[@]}"; do
    ip_set=" ${chosen_ips[$i]} "
    for d in ${target_domains[$i]}; do
      got="$(getent ahostsv4 "$d" 2>/dev/null | awk 'NR == 1 { print $1 }')"
      log "解析自检 $d -> ${got:-<无结果>}"
      [[ -n "$got" && "$ip_set" == *" $got "* ]] \
        || log "警告: $d 当前解析结果不是刚写入的受管 IP 之一（可能有 DNS 缓存）"
    done
  done
fi

log "完成"
