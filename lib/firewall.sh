#!/usr/bin/env bash

firewall_backend() {
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then echo firewalld
  elif command -v ufw >/dev/null; then echo ufw
  elif command -v firewall-cmd >/dev/null; then echo firewalld
  elif command -v nft >/dev/null; then echo nft
  else echo none; fi
}

parse_port_spec() {
  local spec="$1" proto="$2" start end
  [[ "$proto" = tcp || "$proto" = udp ]] || return 1
  if [[ "$spec" =~ ^([0-9]+)(:([0-9]+))?$ ]]; then
    start="${BASH_REMATCH[1]}"; end="${BASH_REMATCH[3]:-}"
    valid_port "$start" || return 1
    [ -z "$end" ] || { valid_port "$end" && [ "$start" -le "$end" ]; }
  else return 1; fi
}

ensure_firewall() {
  FIREWALL_BACKEND="$(firewall_backend)"
  [ "$FIREWALL_BACKEND" != none ] && return 0
  warn "未检测到防火墙，将安装发行版默认防火墙"
  case "$PKG_FAMILY" in
    apt) pkg_install ufw || return 1;;
    dnf|yum) pkg_install firewalld && run systemctl enable --now firewalld || return 1;;
    apk) pkg_install nftables && run rc-update add nftables default || return 1;;
    *) die "当前系统没有可用的防火墙安装方案"; return 1;;
  esac
  FIREWALL_BACKEND="$(firewall_backend)"
  [ "$FIREWALL_BACKEND" != none ] || { die "防火墙安装后仍不可用"; return 1; }
}

firewall_rule_present() {
  local fw="$1" spec="$2" proto="$3" normalized
  case "$fw" in
    ufw) ufw status 2>/dev/null | awk -v rule="$spec/$proto" '$1==rule && $2=="ALLOW"{found=1} END{exit !found}' ;;
    firewalld) normalized="${spec/:/-}"; firewall-cmd --query-port="$normalized/$proto" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

firewall_apply() {
  local action="$1" spec="$2" proto="$3" fw label own_transaction=0 already=0
  # Consumed by SSH rollback logic in another sourced module.
  # shellcheck disable=SC2034
  FIREWALL_LAST_CHANGED=0
  parse_port_spec "$spec" "$proto" || { die "端口格式无效；示例 80 或 8000:8100，协议 tcp/udp"; return; }
  if [ "$DRY_RUN" = 1 ]; then printf '[DRY-RUN] 防火墙 %s %s/%s\n' "$action" "$spec" "$proto"; plan_only; return 0; fi
  if ! ensure_firewall; then [ -z "${VMT_TRANSACTION_ID:-}" ] || transaction_finish failed; return 1; fi
  fw="$FIREWALL_BACKEND"
  firewall_rule_present "$fw" "$spec" "$proto" && already=1 || true
  if [ "$action" = open ] && [ "$already" = 1 ]; then
    ok "$spec/$proto 已经放行，无需修改"; return 0
  fi
  if [ "$action" = close ] && [ "$already" = 0 ]; then
    ok "$spec/$proto 原本未放行，无需修改"; return 0
  fi
  if [ "${VMT_UNDOING:-0}" != 1 ]; then
    if [ -z "${VMT_TRANSACTION_ID:-}" ]; then transaction_begin firewall || return; own_transaction=1; fi
    [ "$action" = open ] && transaction_note "firewall_undo=close|$spec|$proto" || transaction_note "firewall_undo=open|$spec|$proto"
    if [ "$own_transaction" = 1 ] && [ "$action" = close ] &&
       ! network_rollback_arm "$VMT_TRANSACTION_ID"; then
      transaction_finish failed; return 1
    fi
  fi
  case "$fw:$action" in
    ufw:open) run ufw allow "$spec/$proto" || { transaction_finish failed; return 1; } ;;
    ufw:close) run ufw delete allow "$spec/$proto" || { transaction_finish failed; return 1; } ;;
    firewalld:open)
      run firewall-cmd --permanent --add-port="${spec/:/-}/$proto" || { transaction_finish failed; return 1; }
      if ! run firewall-cmd --reload; then firewall-cmd --permanent --remove-port="${spec/:/-}/$proto" >/dev/null 2>&1 || true; firewall-cmd --reload >/dev/null 2>&1 || true; transaction_finish rolled-back; die "firewalld 重载失败，已尝试撤销规则"; return; fi
      ;;
    firewalld:close)
      run firewall-cmd --permanent --remove-port="${spec/:/-}/$proto" || { transaction_finish failed; return 1; }
      if ! run firewall-cmd --reload; then firewall-cmd --permanent --add-port="${spec/:/-}/$proto" >/dev/null 2>&1 || true; firewall-cmd --reload >/dev/null 2>&1 || true; transaction_finish rolled-back; die "firewalld 重载失败，已尝试恢复规则"; return; fi
      ;;
    nft:*) die "检测到原生 nftables。为避免覆盖现有规则，请使用 nft 管理器人工维护"; transaction_finish failed; return 1 ;;
    *) die "没有可管理的防火墙"; transaction_finish failed; return 1 ;;
  esac
  # shellcheck disable=SC2034
  FIREWALL_LAST_CHANGED=1
  [ "$action" = open ] && label="开放" || label="关闭"
  [ "$own_transaction" = 1 ] && transaction_finish success
  ok "已${label} $spec/$proto"
}

firewall_open_ui() { local p proto; read -r -p "端口或范围（如 443 / 8000:8100）: " p; read -r -p "协议 tcp/udp [tcp]: " proto; firewall_apply open "$p" "${proto:-tcp}"; }
firewall_close_ui() { local p proto; read -r -p "端口或范围: " p; read -r -p "协议 tcp/udp [tcp]: " proto; firewall_apply close "$p" "${proto:-tcp}"; }
firewall_status() {
  local fw; fw="$(open_all_backend)"; say "防火墙后端: $fw"
  if [ -f "$STATE_DIR/firewall-open-all.state" ]; then
    if grep -Fxq 'persistent=1' "$STATE_DIR/firewall-open-all.state"; then
      say "全部端口：已配置重启后放行（菜单 20 撤销）"
    else
      warn "有旧版或未完成的开放记录，请运行菜单 19 修复持久化，或用菜单 20 撤销"
    fi
  fi
  case "$fw" in ufw) ufw status verbose;; firewalld) firewall-cmd --state; firewall-cmd --list-all;; nft) nft list ruleset;; *) warn "未安装防火墙";; esac
  printf '\n监听端口:\n'; ss -lntup 2>/dev/null || true
}

ufw_inactive_incoming_policy() {
  awk '
    /^[[:space:]]*DEFAULT_INPUT_POLICY[[:space:]]*=/ {
      policy = $0
      sub(/^[^=]*=[[:space:]]*/, "", policy)
      sub(/[[:space:]]*#.*/, "", policy)
      sub(/[[:space:]]+$/, "", policy)
      if (policy ~ /^"[^"]*"$/ || policy ~ /^\047[^\047]*\047$/)
        policy = substr(policy, 2, length(policy) - 2)
      count++
    }
    END {
      if (count != 1) exit 1
      if (policy == "ACCEPT") print "allow"
      else if (policy == "DROP") print "deny"
      else if (policy == "REJECT") print "reject"
      else exit 1
    }
  ' "$1"
}

# A second open-all repairs boot settings without replacing the first undo record.
open_all_save() {
  local pending
  pending="$(mktemp "$state_file.XXXXXX")" || return 1
  if ! printf '%s\n' "$1" >"$pending" || ! mv -f -- "$pending" "$state_file"; then
    rm -f -- "$pending"
    die "无法保存防火墙恢复记录"; return
  fi
}

open_all_backend() {
  local fw
  fw="$(firewall_backend)"
  # A disabled frontend can coexist with a boot-loaded native ruleset.
  if [ "$fw" != nft ] && command -v nft >/dev/null &&
     { systemctl is-active --quiet nftables.service 2>/dev/null ||
       rc-service nftables status >/dev/null 2>&1; }; then
    case "$fw" in
      ufw) if LC_ALL=C LANGUAGE=C ufw status 2>/dev/null | grep -q '^Status: inactive'; then fw=nft; fi ;;
      firewalld) if ! firewall-cmd --state >/dev/null 2>&1; then fw=nft; fi ;;
    esac
  fi
  printf '%s\n' "$fw"
}

open_all_enable() {
  local service="$1" enabled
  case "$init" in
    systemd)
      enabled="$(systemctl is-enabled "$service.service" 2>/dev/null)" || true
      case "$enabled" in
        enabled) return 0 ;;
        disabled|enabled-runtime) ;;
        *) die "无法启用 $service 开机加载（$enabled）"; return ;;
      esac
      ;;
    openrc)
      if [ -L "/etc/runlevels/boot/$service" ] || [ -L "/etc/runlevels/default/$service" ]; then return 0; fi
      ;;
  esac
  if ! grep -Fxq "enabled_by_tool=$service" "$state_file"; then
    printf 'enabled_by_tool=%s\n' "$service" >>"$state_file" || return 1
  fi
  case "$init" in
    systemd) run systemctl enable "$service.service" && systemctl is-enabled --quiet "$service.service" ;;
    openrc) run rc-update add "$service" default && [ -L "/etc/runlevels/default/$service" ] ;;
  esac
}

open_all_disable() {
  local service="$1"
  grep -Fxq "enabled_by_tool=$service" "$state_file" || return 0
  case "$init" in
    systemd)
      if [ "$service" = vps-toolkit-open-all ] && [ ! -e /etc/systemd/system/vps-toolkit-open-all.service ]; then return 0; fi
      run systemctl disable "$service.service" ;;
    openrc)
      if [ -L "/etc/runlevels/default/$service" ]; then run rc-update del "$service" default; fi ;;
    *) die "无法恢复 $service 的开机状态"; return ;;
  esac
}

open_all_ufw() {
  local status active policy proto
  status="$(LC_ALL=C LANGUAGE=C ufw status verbose)" || return 1
  if [ ! -f "$state_file" ]; then
    case "$status" in
      'Status: active'*) active=active
        policy="$(sed -nE 's/^Default:[[:space:]]+([a-z]+)[[:space:]]+\(incoming\).*/\1/p' <<<"$status")" ;;
      'Status: inactive'*) active=inactive
        policy="$(ufw_inactive_incoming_policy /etc/default/ufw)" || policy= ;;
      *) die "无法识别 UFW 启用状态"; return ;;
    esac
    [[ "$policy" =~ ^(allow|deny|reject)$ ]] || { die "无法识别 UFW 原入站策略"; return; }
    open_all_save "backend=ufw
prior_incoming=$policy
prior_active=$active" || return 1
  fi
  open_all_enable ufw || return 1
  run ufw default allow incoming || return 1
  # Also repair ENABLED=no when runtime rules are already active.
  run ufw --force enable || return 1
  status="$(LC_ALL=C LANGUAGE=C ufw status verbose)" || return 1
  # Explicit deny rules precede the default policy. Only prepend when needed,
  # and never replace an existing all-ports rule or its user-supplied comment.
  if grep -Eq '[[:space:]](DENY|REJECT|LIMIT)[[:space:]]+IN[[:space:]]' <<<"$status"; then
    for proto in tcp udp; do
      if grep -Eq "^1:65535/${proto}[[:space:]].*ALLOW IN" <<<"$status"; then continue; fi
      if ! grep -Fxq 'ufw_prepend=1' "$state_file"; then
        printf 'ufw_prepend=1\n' >>"$state_file" || return 1
      fi
      run ufw prepend allow in proto "$proto" to any port 1:65535 comment vps-toolkit-open-all || return 1
    done
  fi
  [[ "$status" == 'Status: active'* && "$status" == *'allow (incoming)'* ]] &&
    [ "$(ufw_inactive_incoming_policy /etc/default/ufw)" = allow ] &&
    grep -Eiq '^ENABLED=yes[[:space:]]*$' /etc/ufw/ufw.conf
}

restore_all_ufw() {
  local policy active numbered index
  policy="$(sed -n 's/^prior_incoming=//p' "$state_file")"
  active="$(sed -n 's/^prior_active=//p' "$state_file")"
  [[ "$policy" =~ ^(allow|deny|reject)$ && "$active" =~ ^(active|inactive)$ ]] ||
    { die "UFW 恢复记录无效"; return; }
  if grep -Fxq 'ufw_prepend=1' "$state_file"; then
    numbered="$(LC_ALL=C LANGUAGE=C ufw status numbered)" || return 1
    if [[ "$numbered" == 'Status: inactive'* ]]; then
      die "UFW 当前停用，无法核对带标记的规则，请先恢复 UFW 再重试"; return
    fi
    while read -r index; do
      run ufw --force delete "$index" || return 1
    done < <(sed -nE 's/^\[[[:space:]]*([0-9]+)\][[:space:]]+1:65535\/(tcp|udp)[[:space:]].*# vps-toolkit-open-all[[:space:]]*$/\1/p' <<<"$numbered" | sort -rn)
    numbered="$(LC_ALL=C LANGUAGE=C ufw status numbered)" || return 1
    if grep -q '# vps-toolkit-open-all[[:space:]]*$' <<<"$numbered"; then
      die "仍有 UFW 放行规则未撤销，请检查 ufw status numbered"; return
    fi
    sed -i '/^ufw_prepend=1$/d' "$state_file" || return 1
  fi
  # If UFW was off, disable it before restoring a possibly restrictive policy.
  if [ "$active" = inactive ]; then run ufw --force disable || return 1; fi
  run ufw default "$policy" incoming || return 1
  if [ "$active" = active ]; then run ufw --force enable || return 1; fi
  open_all_disable ufw
}

# A separate rich rule avoids coalescing/removing existing smaller port ranges.
firewalld_all_rule() {
  local action="$1" zone="$2" proto="$3" layer="$4" rule rc marker
  local -a cmd=(firewall-cmd "--zone=$zone")
  [[ "$zone" =~ ^[[:alnum:]_.-]+$ && "$proto" =~ ^(tcp|udp)$ && "$layer" =~ ^(permanent|runtime)$ ]] || return 1
  if [ "$layer" = permanent ]; then cmd+=(--permanent); fi
  rule="rule priority=\"-32000\" port port=\"1-65535\" protocol=\"$proto\" accept"
  if "${cmd[@]}" --query-rich-rule="$rule" >/dev/null; then
    [ "$action" = add ] && return 0
  else
    rc=$?
    [ "$rc" = 1 ] || return "$rc"
    [ "$action" = remove ] && return 0
    marker="rich=$zone|$proto|$layer"
    if ! grep -Fxq "$marker" "$state_file"; then
      printf '%s\n' "$marker" >>"$state_file" || return 1
    fi
  fi
  run "${cmd[@]}" "--$action-rich-rule=$rule" || return 1
  if [ "$action" = add ]; then "${cmd[@]}" --query-rich-rule="$rule" >/dev/null; fi
}

open_all_firewalld() {
  local default_zone active zone proto layer
  [ -f "$state_file" ] || open_all_save 'backend=firewalld' || return 1
  open_all_enable firewalld || return 1
  if ! firewall-cmd --state >/dev/null 2>&1; then
    case "$init" in
      systemd) run systemctl start firewalld || return 1 ;;
      openrc) run rc-service firewalld start || return 1 ;;
    esac
    printf 'started_by_tool=firewalld\n' >>"$state_file" || return 1
  fi
  default_zone="$(firewall-cmd --get-default-zone)" || return 1
  active="$(firewall-cmd --get-active-zones)" || return 1
  [ -n "$default_zone" ] || return 1
  while read -r zone; do
    for proto in tcp udp; do
      for layer in permanent runtime; do
        firewalld_all_rule add "$zone" "$proto" "$layer" || return 1
      done
    done
  done < <(printf '%s\n' "$default_zone" "$active" | awk '/^[^[:space:]]/ && !seen[$1]++ {print $1}')
}

restore_all_firewalld() {
  local zone proto layer rc
  while IFS='|' read -r zone proto layer; do
    firewalld_all_rule remove "$zone" "$proto" "$layer" || return 1
  done < <(sed -n 's/^rich=//p' "$state_file")
  # Records from v2.3.8 and earlier used port ranges in the default zone.
  if grep -q '^added_' "$state_file"; then
    for proto in tcp udp; do
      grep -Eq "^added_${proto}=[01]$" "$state_file" || return 1
      grep -Fxq "added_$proto=1" "$state_file" || continue
      if firewall-cmd --permanent --query-port="1-65535/$proto" >/dev/null; then
        run firewall-cmd --permanent --remove-port="1-65535/$proto" || return 1
      else
        rc=$?; [ "$rc" = 1 ] || return "$rc"
      fi
    done
    run firewall-cmd --reload || return 1
  fi
  open_all_disable firewalld || return 1
  if grep -Fxq 'started_by_tool=firewalld' "$state_file"; then
    case "$init" in
      systemd) run systemctl stop firewalld ;;
      openrc) run rc-service firewalld stop ;;
    esac
  fi
}

nft_open_all_boot() {
  local service=vps-toolkit-open-all target source="$VMT_BASE_DIR/lib/nft_open_all.sh"
  local helper=/etc/vps-toolkit-open-all.sh pending
  case "$init" in
    systemd) target="/etc/systemd/system/$service.service" ;;
    openrc) target="/etc/init.d/$service" ;;
    *) die "无法识别 nftables 开机服务管理器"; return ;;
  esac
  if [ "$1" = remove ]; then
    open_all_disable "$service" || return 1
    rm -f -- "$target" "$helper" || return 1
    if [ "$init" = systemd ]; then run systemctl daemon-reload || return 1; fi
    return 0
  fi

  if ! grep -Fxq 'boot_helper=1' "$state_file"; then
    if [ -e "$target" ] || [ -e "$helper" ]; then die "开机服务文件已存在，请检查 $target 和 $helper"; return; fi
    printf 'boot_helper=1\n' >>"$state_file" || return 1
  fi
  install -m 0700 "$source" "$helper" || return 1
  pending="$(mktemp "$target.XXXXXX")" || return 1
  if [ "$init" = systemd ]; then
    cat >"$pending" <<'EOF'
[Unit]
Description=VPS Toolkit persistent TCP/UDP input rules
After=nftables.service netfilter-persistent.service iptables.service ip6tables.service network.target ufw.service firewalld.service
[Service]
Type=oneshot
ExecStart=/bin/bash /etc/vps-toolkit-open-all.sh apply boot
[Install]
WantedBy=multi-user.target
EOF
  else
    cat >"$pending" <<'EOF'
#!/sbin/openrc-run
depend() { after nftables iptables ip6tables ufw firewalld; }
start() { /bin/bash /etc/vps-toolkit-open-all.sh apply boot; }
EOF
  fi && mv -f -- "$pending" "$target" || { rm -f -- "$pending"; return 1; }
  if [ "$init" = systemd ]; then
    chmod 0644 "$target" && run systemctl daemon-reload || return 1
  else
    chmod 0755 "$target" || return 1
  fi
  open_all_enable "$service"
}

open_all_nft() {
  local backup
  if [ ! -f "$state_file" ]; then
    backup="$(mktemp "$BACKUP_DIR/nftables-before-open-all.XXXXXXXX")" || return 1
    nft list ruleset >"$backup" || { rm -f -- "$backup"; return 1; }
    open_all_save "backend=nft
backup=$backup
tagged=1" || return 1
  fi
  nft_open_all_boot install || return 1
  run bash "$VMT_BASE_DIR/lib/nft_open_all.sh" apply
}

restore_all_nft() {
  local backup rules
  if grep -Fxq 'boot_helper=1' "$state_file"; then
    nft_open_all_boot remove || return 1
    run bash "$VMT_BASE_DIR/lib/nft_open_all.sh" remove || return 1
    [ "$fw" = nft ] || return 0
  fi
  if ! grep -Fxq 'tagged=1' "$state_file"; then
    # Legacy versions flushed everything. Do not duplicate rules already
    # reloaded at boot, or overwrite a new ruleset installed since then.
    backup="$(sed -n 's/^backup=//p' "$state_file")"
    [ -f "$backup" ] || { die "旧版 nftables 备份不存在"; return; }
    rules="$(nft list ruleset)" || return 1
    if [ -z "$rules" ]; then
      run nft -f "$backup" || return 1
    elif [ "$rules" != "$(cat "$backup")" ]; then
      warn "检测到重启后已加载的规则，保留当前配置。旧版完整备份：$backup"
    fi
    rm -f -- "$STATE_DIR/nftables-last-backup" || return 1
  fi
}

firewall_all_change() {
  local action="$1" state_file="$STATE_DIR/firewall-open-all.state" fw recorded init result
  init="$(detect_init_system)"
  fw="$(open_all_backend)"
  if [ -e "$state_file" ]; then
    recorded="$(sed -n 's/^backend=//p' "$state_file")" || return 1
    if [ "$action" = restore ] && [ "$recorded" = nft ] && [ "$fw" != nft ] &&
       grep -Fxq 'boot_helper=1' "$state_file"; then
      # The administrator switched managers. Only undo our tagged nft rules.
      restore_all_nft && rm -f -- "$state_file"
      return
    fi
    if [ "$fw" != "$recorded" ]; then
      die "当前防火墙 $fw 与恢复记录 $recorded 不一致，请先检查后端"; return
    fi
  elif [ "$action" = restore ]; then
    die "没有找到本工具记录的开放全部端口状态"; return
  fi
  if [ "$action" = open ]; then
    case "$init" in systemd|openrc) ;; *) die "无法识别开机服务管理器，无法保证重启后生效"; return ;; esac
    if [ "$fw" = none ]; then ensure_firewall || return 1; fw="$FIREWALL_BACKEND"; fi
    if [ -f "$state_file" ]; then
      case "$fw" in
        ufw)
          grep -Eq '^prior_incoming=(allow|deny|reject)$' "$state_file" &&
            grep -Eq '^prior_active=(active|inactive)$' "$state_file" || { die "原 UFW 恢复记录不完整"; return; } ;;
        nft)
          grep -q '^backup=.' "$state_file" || { die "原 nftables 恢复记录不完整"; return; } ;;
      esac
      sed -i '/^persistent=/d' "$state_file" || return 1
    fi
  fi
  case "$action:$fw" in
    open:ufw) open_all_ufw ;;
    open:firewalld) open_all_firewalld ;;
    open:nft) open_all_nft ;;
    restore:ufw) restore_all_ufw ;;
    restore:firewalld) restore_all_firewalld ;;
    restore:nft) restore_all_nft ;;
    *) die "没有可管理的防火墙"; return ;;
  esac
  result=$?
  [ "$result" = 0 ] || return "$result"
  if [ "$action" = open ]; then
    printf 'persistent=1\n' >>"$state_file" || return 1
  else
    rm -f -- "$state_file" || return 1
  fi
}

firewall_open_all() {
  risk_preview "永久开放全部端口" "重启后继续允许 TCP/UDP 入站，可能暴露数据库和内部 API" "菜单第 20 项可撤销，重复执行会保留首次恢复记录" || return 0
  if plan_only; then return 0; fi
  operation_lock_acquire firewall-all || return
  if ! firewall_all_change open; then
    operation_lock_release
    die "未完成持久化，请检查错误和恢复记录，可通过菜单第 20 项撤销"; return
  fi
  operation_lock_release
  ok "机内防火墙已配置重启后放行全部端口。云安全组仍需单独配置"
}

firewall_restore_default() {
  risk_preview "恢复入站防火墙" "撤销开放全部端口及本次开机配置" "必须先单独放行当前 SSH 端口，否则可能失联" || return 0
  if plan_only; then return 0; fi
  operation_lock_acquire firewall-all || return
  if ! firewall_all_change restore; then
    operation_lock_release
    die "撤销未完成，请检查错误并重试"; return
  fi
  operation_lock_release
  ok "已撤销全部端口开放规则和本次开机配置"
}
